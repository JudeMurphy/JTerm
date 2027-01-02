use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::{BufRead, BufReader, Write},
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Child, Command, Stdio},
    sync::mpsc::{Receiver, channel},
    thread,
    time::Duration,
};

fn binary() -> Command {
    let mut cmd = Command::new(
        env::var_os("JTERM_JOBS").unwrap_or_else(|| env!("CARGO_BIN_EXE_jterm-jobs").into()),
    );
    cmd.env_clear()
        .env("PATH", "/usr/bin:/bin")
        // No library below this home, whatever is installed on the Mac.
        .env("HOME", env!("CARGO_MANIFEST_DIR"))
        .env("LC_ALL", "C");
    cmd
}

struct Client {
    child: Child,
    events: Receiver<Value>,
    ready: Value,
}
impl Client {
    fn open(args: &[&str]) -> Self {
        Self::start(binary().args(args))
    }
    fn start(command: &mut Command) -> Self {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let output = child.stdout.take().unwrap();
        let (tx, events) = channel();
        thread::spawn(move || {
            for line in BufReader::new(output).lines() {
                if tx
                    .send(serde_json::from_str(&line.unwrap()).unwrap())
                    .is_err()
                {
                    break;
                }
            }
        });
        let mut c = Self {
            child,
            events,
            ready: Value::Null,
        };
        c.ready = c.event();
        assert_eq!(c.ready["event"], "ready");
        c
    }

    fn event(&self) -> Value {
        self.events
            .recv_timeout(Duration::from_secs(10))
            .expect("missing event")
    }
    fn send(&mut self, request: Value) {
        writeln!(self.child.stdin.as_mut().unwrap(), "{request}").unwrap()
    }
    fn finish(&mut self) {
        drop(self.child.stdin.take());
        assert!(matches!(
            self.events.recv_timeout(Duration::from_secs(10)),
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected)
        ));
        assert!(self.child.wait().unwrap().success());
    }
    fn done(&self, id: u32) -> Value {
        loop {
            let e = self.event();
            match e["event"].as_str() {
                Some("done") => {
                    assert_eq!(e["id"], id);
                    return e;
                }
                Some("queued" | "started") => {}
                _ => panic!("unexpected event {e}"),
            }
        }
    }
}
impl Drop for Client {
    fn drop(&mut self) {
        if self.child.try_wait().unwrap().is_none() {
            // SAFETY: Send only to this test's live runner on failure.
            unsafe {
                libc::kill(self.child.id() as i32, libc::SIGTERM);
            }
        }
        let _ = self.child.wait();
    }
}

fn data(e: &Value) -> Vec<u8> {
    if let Some(text) = e["text"].as_str() {
        text.as_bytes().to_vec()
    } else {
        STANDARD.decode(e["base64"].as_str().unwrap()).unwrap()
    }
}

#[test]
fn incremental_binary_streams_and_signals() {
    let mut c = Client::open(&[]);
    let args = ["/usr/bin/printf", "%s", "$(exit 23) * \nπ"];
    c.send(json!({"op":"run","id":7,"argv":args}));
    c.send(json!({"op":"run","id":8,"argv":["/bin/sh","-c","printf '\\000\\377' >&2; kill -TERM $$"],"after":[7]}));
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    loop {
        let e = c.event();
        match (e["event"].as_str(), e["id"].as_u64()) {
            (Some("output"), Some(7)) => {
                assert_eq!(e["stream"], "stdout");
                stdout.extend(data(&e));
            }
            (Some("output"), Some(8)) => {
                assert_eq!(e["stream"], "stderr");
                stderr.extend(data(&e));
            }
            (Some("done"), Some(7)) => {
                assert_eq!(e["status"], 0);
                assert_eq!(stdout, args[2].as_bytes())
            }
            (Some("done"), Some(8)) => {
                assert_eq!(e["signal"], libc::SIGTERM);
                assert_eq!(stderr, [0, 255]);
                break;
            }
            (Some("queued" | "started"), _) => {}
            _ => panic!("unexpected event {e}"),
        }
    }
    c.finish();
}

#[test]
fn partial_frame_does_not_block_delivery_and_cancel_stops_group() {
    let mut c = Client::open(&["--jobs", "1"]);
    c.send(json!({"op":"run","id":1,"argv":["/bin/sh","-c","printf ready; /bin/sleep 25; printf continued"]}));
    c.send(json!({"op":"run","id":2,"argv":["/bin/echo","never"]}));
    c.child
        .stdin
        .as_mut()
        .unwrap()
        .write_all(br#"{"op":"cancel","#)
        .unwrap();
    loop {
        let e = c.event();
        if e["event"] == "output" {
            assert_eq!(data(&e), b"ready");
            break;
        }
        assert!(e["event"] == "queued" || e["event"] == "started" && e["id"] == 1);
    }
    c.child
        .stdin
        .as_mut()
        .unwrap()
        .write_all(b"\"id\":2}\n")
        .unwrap();
    assert_eq!(c.done(2)["error"], "canceled before start");
    c.send(json!({"op":"cancel","id":1}));
    let done = c.done(1);
    assert_eq!(done["canceled"], true);
    assert_eq!(done["signal"], libc::SIGKILL);
    c.finish();
}

#[test]
fn positional_or_ambiguous_requests_never_start_jobs() {
    let dir = tempfile::tempdir().unwrap();
    let marker = dir.path().join("must-stay-absent");
    let argv = json!(["/usr/bin/touch", marker]);
    let mut c = Client::open(&[]);
    let invalid = [
        format!(r#" ["run",1,{argv}]"#),
        format!(r#"{{"op":"run","id":1,"id":2,"argv":{argv}}}"#),
        format!(r#"{{"op":"run","op":"cancel","id":1,"argv":{argv}}}"#),
        format!(r#"{{"op":"run","id":1,"argv":{argv}}}{{}}"#),
        format!(r#"{{"op":"run","id":1,"argv":{argv},"unknown":true}}"#),
    ];
    for frame in invalid {
        writeln!(c.child.stdin.as_mut().unwrap(), "{frame}").unwrap();
        assert_eq!(c.event()["event"], "error");
    }
    write!(
        c.child.stdin.as_mut().unwrap(),
        r#"{{"op":"run","id":1,"argv":{argv}}}"#
    )
    .unwrap();
    drop(c.child.stdin.take());
    assert_eq!(c.event()["event"], "error");
    c.finish();
    assert!(!marker.exists());
}

#[test]
fn termination_with_stalled_reader_reaps_noisy_child() {
    let mut child = binary()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let cmd = "echo $$; exec /bin/dd if=/dev/zero bs=65536 count=64";
    writeln!(
        input,
        "{}",
        json!({"op":"run","id":1,"argv":["/bin/sh","-c",cmd]})
    )
    .unwrap();
    let job: i32 = loop {
        let mut line = String::new();
        assert_ne!(output.read_line(&mut line).unwrap(), 0);
        let row: Value = serde_json::from_str(&line).unwrap();
        if row["event"] == "output" {
            let bytes = data(&row);
            let pid = bytes.split(|b| *b == b'\n').next().unwrap();
            break std::str::from_utf8(pid).unwrap().parse().unwrap();
        }
    };
    // Leave stdout open but unread, long enough for the event pipe to fill.
    thread::sleep(Duration::from_millis(100));
    // SAFETY: Runner is our live, unreaped child.
    assert_eq!(unsafe { libc::kill(child.id() as i32, libc::SIGTERM) }, 0);
    for _ in 0..100 {
        if let Some(status) = child.try_wait().unwrap() {
            assert_eq!(status.code(), Some(2));
            // SAFETY: Signal zero checks existence without affecting the process.
            assert_eq!(unsafe { libc::kill(job, 0) }, -1);
            assert_eq!(
                std::io::Error::last_os_error().raw_os_error(),
                Some(libc::ESRCH)
            );
            return;
        }
        thread::sleep(Duration::from_millis(10));
    }
    drop(output);
    drop(input);
    let _ = child.wait();
    panic!("stalled event pipe prevented shutdown");
}

#[test]
fn null_input_announces_ready_and_exits() {
    let output = binary().stdin(Stdio::null()).output().unwrap();
    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty());
    let ready: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(ready["event"], "ready");
}

#[test]
fn regular_file_input_reaches_eof() {
    for request in [
        "",
        "{\"op\":\"run\",\"id\":1,\"argv\":[\"/usr/bin/true\"]}\n",
    ] {
        let mut input = tempfile::NamedTempFile::new().unwrap();
        input.write_all(request.as_bytes()).unwrap();
        let mut child = binary()
            .stdin(input.reopen().unwrap())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let start = std::time::Instant::now();
        while child.try_wait().unwrap().is_none() {
            if start.elapsed() > Duration::from_secs(3) {
                let _ = child.kill();
                let _ = child.wait();
                panic!("input file stalled at EOF");
            }
            thread::sleep(Duration::from_millis(5));
        }
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success());
        let text = String::from_utf8(output.stdout).unwrap();
        assert_eq!(text.contains("\"event\":\"done\""), !request.is_empty());
    }
}

#[test]
fn closing_event_pipe_stops_quiet_job() {
    let mut child = binary()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut input = child.stdin.take().unwrap();
    writeln!(
        input,
        "{}",
        json!({"op":"run","id":1,"argv":["/bin/sleep","8"]})
    )
    .unwrap();
    for expected in ["ready", "queued", "started"] {
        let mut line = String::new();
        output.read_line(&mut line).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&line).unwrap()["event"],
            expected
        );
    }
    drop(output);
    let (tx, rx) = channel();
    thread::spawn(move || tx.send(child.wait().unwrap()).ok());
    assert_eq!(
        rx.recv_timeout(Duration::from_secs(3)).unwrap().code(),
        Some(2)
    );
}

#[test]
fn exit_after_closed_pipes_and_failed_dependencies() {
    let mut c = Client::open(&["--jobs", "2"]);
    c.send(json!({"op":"run","id":1,"argv":["/bin/sh","-c","exec 1>&- 2>&-; sleep .05; exit 37"]}));
    c.send(json!({"op":"run","id":2,"argv":["/usr/bin/true"],"after":[1]}));
    c.send(json!({"op":"run","id":3,"argv":["/usr/bin/true"],"after":[2]}));
    assert_eq!(c.done(1)["status"], 37);
    for id in [2, 3] {
        assert_eq!(c.done(id)["error"], "dependency failed")
    }
    c.send(json!({"op":"run","id":4,"argv":["/no/such/jterm-executable"]}));
    assert!(c.done(4)["error"].is_string());
    c.send(json!({"op":"run","id":5,"argv":["/usr/bin/true"]}));
    assert_eq!(c.done(5)["ok"], true);
    c.finish();
}

#[test]
fn preview_is_bounded_and_logs_are_complete() {
    let dir = tempfile::tempdir().unwrap();
    let mut c = Client::open(&["--logs", dir.path().to_str().unwrap(), "--preview", "24577"]);
    let root = Path::new(c.ready["logs"].as_str().unwrap());
    assert!(root.starts_with(dir.path()));
    assert_eq!(fs::metadata(root).unwrap().permissions().mode() & 0o077, 0);
    let root = root.to_owned();
    c.send(json!({"op":"run","id":23,"argv":["/bin/sh","-c","head -c 524288 /dev/zero; head -c 524288 /dev/zero >&2"]}));
    let mut offsets = [0, 0];
    loop {
        let e = c.event();
        if e["event"] == "done" {
            assert_eq!(e["truncated"], true);
            assert_eq!(e["stdout_bytes"], 524288);
            assert_eq!(e["stderr_bytes"], 524288);
            assert_eq!(e["status"], 0);
            break;
        }
        if e["event"] == "output" {
            let i = usize::from(e["stream"] == "stderr");
            assert_eq!(e["offset"], offsets[i]);
            let bytes = data(&e);
            assert!(bytes.iter().all(|b| *b == 0));
            offsets[i] += bytes.len();
        }
    }
    c.finish();
    assert_eq!(offsets, [24577, 24577]);
    for stream in ["stdout", "stderr"] {
        let path = root.join(format!("23.{stream}"));
        assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o077, 0);
        assert_eq!(fs::read(path).unwrap(), vec![0; 524288]);
    }
}

#[test]
fn interleaved_jobs_preserve_both_streams_and_offsets() {
    let mut c = Client::open(&["--jobs", "16"]);
    let cmd = r#"printf '%65536s' "$1"; printf '%65536s' "err$1" >&2"#;
    for id in 1..=32 {
        c.send(json!({"op":"run","id":id,"argv":["/bin/sh","-c",cmd,"probe",id.to_string()]}));
    }
    drop(c.child.stdin.take());
    let mut streams = vec![[Vec::new(), Vec::new()]; 33];
    let mut completed = [false; 33];
    let mut remaining = 32;
    while remaining > 0 {
        let e = c.event();
        let id = e["id"].as_u64().unwrap() as usize;
        assert!(!completed[id]);
        match e["event"].as_str().unwrap() {
            "queued" | "started" => {}
            "output" => {
                let i = match e["stream"].as_str().unwrap() {
                    "stdout" => 0,
                    "stderr" => 1,
                    _ => panic!("{e}"),
                };
                let stream = &mut streams[id][i];
                assert_eq!(e["offset"], stream.len());
                let part = data(&e);
                assert!((1..=16384).contains(&part.len()));
                stream.extend_from_slice(&part);
            }
            "done" => {
                assert_eq!(e["ok"], true);
                assert_eq!(e["stdout_bytes"], 65536);
                assert_eq!(e["stderr_bytes"], 65536);
                for (got, tag) in streams[id].iter().zip([id.to_string(), format!("err{id}")]) {
                    assert_eq!(got.len(), 65536);
                    assert!(got.ends_with(tag.as_bytes()));
                    assert!(got[..65536 - tag.len()].iter().all(|&byte| byte == b' '));
                }
                completed[id] = true;
                remaining -= 1;
            }
            _ => panic!("{e}"),
        }
    }
    c.finish();
}

#[test]
fn one_hundred_tasks_respect_capacity_and_drain_on_eof() {
    let mut c = Client::open(&["--jobs", "4"]);
    assert_eq!(c.ready["jobs"], 4);
    for id in 1..=100 {
        c.send(json!({"op":"run","id":id,"argv":["/usr/bin/printf","%s",id.to_string()]}));
    }
    drop(c.child.stdin.take());
    let mut active = 0;
    let mut results = vec![String::new(); 101];
    for _ in 0..400 {
        let e = c.event();
        let id = e["id"].as_u64().unwrap() as usize;
        match e["event"].as_str().unwrap() {
            "queued" => {}
            "started" => {
                active += 1;
                assert!(active <= 4);
            }
            "output" => results[id].push_str(e["text"].as_str().unwrap()),
            "done" => {
                active -= 1;
                assert_eq!(results[id], id.to_string());
                assert_eq!(e["ok"], true)
            }
            _ => panic!("{e}"),
        }
    }
    assert_eq!(active, 0);
    c.finish();
}

#[test]
fn input_limits_and_recovery() {
    let mut c = Client::open(&[]);
    writeln!(c.child.stdin.as_mut().unwrap(), "{}", "!".repeat(70000)).unwrap();
    assert_eq!(c.event()["event"], "error");
    for invalid in [
        json!({}),
        json!({"op":"run","id":1,"argv":["echo"]}),
        json!({"op":"run","id":1,"argv":["/bin/echo","x\0y"]}),
        json!({"op":"run","id":1,"argv":["/bin/echo"],"after":[2]}),
        json!({"op":"run","id":1,"argv":["/bin/echo"],"cwd":"/"}),
        json!({"op":"read","id":1,"reads":[["pwd"]]}),
        json!({"op":"cancel","id":999}),
    ] {
        c.send(invalid);
        assert_eq!(c.event()["event"], "error")
    }
    let task = json!({"op":"run","id":2,"argv":["/usr/bin/true"]});
    c.send(task.clone());
    assert_eq!(c.done(2)["status"], 0);
    c.send(task);
    assert_eq!(c.event()["event"], "error");
    c.finish();
    for args in [
        ["--preview", "12"],
        ["--jobs", "0"],
        ["--jobs", "101"],
        ["--jcore", "relative"],
        ["--jcore", "/usr/lib/libSystem.B.dylib"],
    ] {
        assert_eq!(binary().args(args).output().unwrap().status.code(), Some(2));
    }
}

#[test]
fn process_only_session_skips_reads_and_keeps_exit_codes() {
    let mut c = Client::open(&["--no-jcore", "--jobs", "4"]);
    assert_eq!(c.ready["jcore"], false);
    c.send(json!({"op":"read","id":1,"reads":[["head","Cargo.toml"]]}));
    assert_eq!(c.event()["error"], "JCore disabled");
    c.send(json!({"op":"run","id":2,"argv":["/usr/bin/false"]}));
    assert_eq!(c.done(2)["status"], 1);
    c.finish();
    for args in [
        &["--no-jcore", "--no-jcore"][..],
        &["--no-jcore", "--jcore", "/missing"],
        &["--jcore", "/missing", "--no-jcore"],
    ] {
        let out = binary().args(args).output().unwrap();
        assert_eq!(out.status.code(), Some(2));
        assert!(out.stderr.starts_with(b"jterm-jobs: usage:"));
    }
}

#[test]
fn a_named_library_must_be_absolute_and_never_falls_back() {
    for (path, message) in [
        ("libjcore.dylib", "absolute library path"),
        ("/missing/libjcore.dylib", "/missing/libjcore.dylib"),
    ] {
        let output = binary().args(["--jcore", path]).output().unwrap();
        assert_eq!(output.status.code(), Some(2));
        assert!(output.stdout.is_empty());
        assert!(String::from_utf8_lossy(&output.stderr).contains(message));
    }
}

#[test]
#[ignore = "requires the installed JCore library"]
fn jcore_reads_between_jobs() {
    // Only this integration test needs the installed library to be discoverable.
    let mut c = Client::start(binary().env("HOME", env::var_os("HOME").unwrap()));
    assert_eq!(c.ready["jcore"], true);
    c.send(json!({"op":"run","id":1,"argv":["/usr/bin/true"]}));
    c.send(json!({"op":"read","id":2,"reads":[["head","-n","1","Cargo.toml"],["index","files","src","main.rs"]],"after":[1]}));
    assert_eq!(c.done(1)["status"], 0);
    let done = c.done(2);
    assert_eq!(done["ok"], true);
    assert_eq!(done["reply"]["results"][0]["out"], "[package]\n");
    assert_eq!(done["reply"]["results"][1]["out"], "src/main.rs\n");
    c.send(json!({"op":"read","id":4,"reads":[["understand","src","dispatch"]]}));
    let done = c.done(4);
    assert_eq!(done["ok"], true);
    let context = &done["reply"]["results"][0]["context"];
    assert_eq!(context["advisory"], true);
    assert_eq!(context["definitions"][0]["path"], "src/main.rs");
    assert_eq!(context["callers"][0]["caller"], "run");
    c.send(json!({"op":"read","id":3,"reads":[["cat","../Exec.rs"],["git","status"],["rm","nonexistent-jterm-job-test-file"]]}));
    let done = c.done(3);
    assert_eq!(done["ok"], false);
    for row in done["reply"]["results"].as_array().unwrap() {
        assert_eq!(row["status"], 2)
    }
    c.finish();
}

#[test]
#[ignore = "requires the installed JCore library"]
fn first_read_shares_its_wave_with_independent_programs() {
    let mut input = tempfile::NamedTempFile::new().unwrap();
    for request in [
        json!({"op":"read","id":1,"reads":[["head","-n","1","Cargo.toml"]]}),
        json!({"op":"run","id":2,"argv":["/usr/bin/true"]}),
        json!({"op":"run","id":3,"argv":["/usr/bin/true"],"after":[1]}),
    ] {
        writeln!(input, "{request}").unwrap();
    }
    for (jobs, expected) in [("1", [1, 2, 3]), ("2", [2, 1, 3])] {
        let out = binary()
            .env("HOME", env::var_os("HOME").unwrap())
            .args(["--jobs", jobs])
            .stdin(input.reopen().unwrap())
            .output()
            .unwrap();
        assert!(out.status.success());
        let mut order = Vec::new();
        let mut done = Vec::new();
        for line in out.stdout.lines() {
            let e: Value = serde_json::from_str(&line.unwrap()).unwrap();
            let id = e["id"].as_u64().unwrap_or_default();
            match e["event"].as_str().unwrap() {
                "ready" => assert_eq!(e["jcore"], true),
                "queued" => {}
                "started" => order.push(id),
                "done" => {
                    assert_eq!(e["ok"], true);
                    if id == 1 {
                        order.push(id);
                    }
                    done.push(id);
                }
                _ => panic!("unexpected event {e}"),
            }
        }
        assert_eq!(order, expected);
        done.sort_unstable();
        assert_eq!(done, [1, 2, 3]);
    }
}

fn together(args: &[&str]) -> (Option<i32>, String) {
    let out = binary().args(args).output().unwrap();
    assert!(
        out.stderr.is_empty(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    (out.status.code(), String::from_utf8(out.stdout).unwrap())
}

/// Headings without the seconds, and every other line as it is.
fn lines(text: &str) -> Vec<String> {
    text.lines()
        .map(
            |l| match (l.starts_with("== "), l.find(", "), l.find(" s: ")) {
                (true, Some(a), Some(b)) => format!("{}:{}", &l[..a], &l[b + 3..]),
                _ => l.to_owned(),
            },
        )
        .collect()
}

#[test]
fn run_prints_in_order_and_keeps_every_exit_code() {
    // The first job ends only after the second one, which writes the file it waits for.
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("go");
    let file = file.to_str().unwrap();
    let wait =
        format!("until [ -e {file} ]; do /bin/sleep 0.01; done; echo late; echo err >&2; exit 3");
    let go = format!("echo early; : > {file}");
    let args = [
        "run",
        "--jobs",
        "4",
        "/bin/sh",
        "-c",
        &wait,
        ":::",
        "sh",
        "-c",
        &go,
        ":::",
        "no-such-tool",
        ":::",
        "sh",
        "-c",
        "kill -9 $$",
    ];
    let (code, text) = together(&args);
    assert_eq!(code, Some(3));
    let rows = lines(&text);
    assert!(rows[0].starts_with("== 1/4 exit 3: /bin/sh -c until"));
    assert_eq!(rows[1..3], ["late", "err"]);
    assert!(rows[3].starts_with("== 2/4 exit 0: sh -c echo early"));
    assert_eq!(rows[4], "early");
    assert_eq!(rows[5], "== 3/4 not started: no-such-tool");
    assert!(rows[6].starts_with("no-such-tool: "));
    assert_eq!(rows[7], "== 4/4 signal 9: sh -c kill -9 $$");
    assert!(
        rows[8].ends_with("FAILED 1 (exit 3), 3 (not started), 4 (signal 9)"),
        "{text}"
    );
    assert_eq!(
        together(&["run", "no-such-tool", ":::", "true"]).0,
        Some(127)
    );
}

#[test]
fn sh_runs_shell_lines_and_reads_no_input() {
    let (code, text) = together(&[
        "sh",
        "printf 'a\\nb\\n' | wc -l | tr -d ' '",
        "cat; echo $((6*7))",
    ]);
    assert_eq!(code, Some(0));
    let rows = lines(&text);
    assert_eq!((rows[1].as_str(), rows[3].as_str()), ("2", "42"));
    assert!(rows[4].contains("all ok"));
}

#[test]
fn run_cuts_long_output_and_saves_all_of_it() {
    let dir = tempfile::tempdir().unwrap();
    let out = binary()
        .env("TMPDIR", dir.path())
        .args([
            "run",
            "--limit",
            "2000",
            "/usr/bin/seq",
            "1",
            "50000",
            ":::",
            "echo",
            "short",
        ])
        .output()
        .unwrap();
    let text = String::from_utf8(out.stdout).unwrap();
    assert!(text.len() < 1500, "{}", text.len());
    let rows: Vec<_> = text.lines().collect();
    assert_eq!(rows[1..4], ["1", "2", "3"]);
    let i = rows.iter().position(|r| r.starts_with("[... ")).unwrap();
    let path = rows[i]
        .split("all in ")
        .nth(1)
        .unwrap()
        .strip_suffix(" ...]")
        .unwrap();
    let all = fs::read(path).unwrap();
    assert_eq!(
        all,
        (1..=50000)
            .map(|n| format!("{n}\n"))
            .collect::<String>()
            .into_bytes()
    );
    assert_eq!(
        fs::metadata(path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let shown: usize = rows[1..]
        .iter()
        .take_while(|r| !r.starts_with("== "))
        .filter(|r| !r.starts_with("["))
        .map(|r| r.len() + 1)
        .sum();
    assert_eq!(
        rows[i].split(' ').nth(1).unwrap().parse::<usize>().unwrap() + shown,
        all.len()
    );
    assert_eq!(rows[rows.len() - 4], "50000");
    // Without a limit nothing is cut and nothing is saved.
    assert!(
        together(&["run", "--limit", "0", "/usr/bin/seq", "1", "50000"])
            .1
            .contains("\n25000\n")
    );
}

#[test]
fn uncapped_binary_report_does_not_duplicate_the_body() {
    const SIZE: usize = 16 * 1024 * 1024;
    let out = Command::new("/usr/bin/time")
        .env("LC_ALL", "C")
        .arg("-l")
        .arg(binary().get_program())
        .args(["run", "--jobs", "1", "--limit", "0", "/usr/bin/head", "-c"])
        .arg(SIZE.to_string())
        .arg("/dev/zero")
        .output()
        .unwrap();
    assert!(out.status.success());
    let (_, body) = out
        .stdout
        .split_at(out.stdout.iter().position(|&b| b == b'\n').unwrap() + 1);
    assert!(body[..SIZE].iter().all(|&b| b == 0));
    assert!(body[SIZE..].starts_with(b"\n== 1 jobs, "));
    let stats = String::from_utf8(out.stderr).unwrap();
    let rss: usize = stats
        .lines()
        .find(|line| line.contains("maximum resident set size"))
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .parse()
        .unwrap();
    assert!(rss < SIZE * 2, "{stats}");
}

#[test]
fn tail_shortens_only_jobs_that_succeed() {
    let dir = tempfile::tempdir().unwrap();
    let run = |args: &[&str]| {
        let out = binary()
            .env("TMPDIR", dir.path())
            .args(args)
            .output()
            .unwrap();
        (out.status.code(), String::from_utf8(out.stdout).unwrap())
    };
    let saved = |note: &str| {
        let path = note.split("all in ").nth(1).unwrap();
        fs::read_to_string(path.strip_suffix(" ...]").unwrap()).unwrap()
    };
    let (code, text) = run(&[
        "sh",
        "--tail",
        "2",
        "seq 1 50",
        "seq 1 2",
        "seq 1 9; exit 4",
        "seq 1 50000",
        "printf 'a\\n\\nb'",
        "true",
    ]);
    assert_eq!(code, Some(4));
    let rows: Vec<_> = text.lines().filter(|r| !r.starts_with("== ")).collect();
    assert!(rows[0].starts_with("[... 135 bytes cut, all in "), "{text}");
    assert!(saved(rows[0]).starts_with("1\n2\n") && saved(rows[0]).ends_with("49\n50\n"));
    assert_eq!(rows[1..5], ["49", "50", "1", "2"]);
    assert_eq!(rows[5..14], ["1", "2", "3", "4", "5", "6", "7", "8", "9"]);
    assert_eq!(saved(rows[14]).lines().count(), 50000);
    assert_eq!(rows[15..17], ["49999", "50000"]);
    assert!(rows[17].starts_with("[... 2 bytes cut, "));
    assert_eq!(rows[18..], ["", "b"]);
    // Nothing but the heading, and still the place of the rest.
    let (code, text) = run(&["run", "--tail", "0", "echo", "hidden", ":::", "true"]);
    assert_eq!((code, text.lines().count()), (Some(0), 4), "{text}");
    assert_eq!(saved(text.lines().nth(1).unwrap()), "hidden\n");
}

#[test]
fn tail_loses_nothing_when_the_rest_cannot_be_saved() {
    let out = binary()
        .env("TMPDIR", "/no/such/folder")
        .args(["sh", "--tail", "1", "seq 3"])
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(0));
    let text = String::from_utf8(out.stdout).unwrap();
    assert_eq!(lines(&text)[1..4], ["1", "2", "3"], "{text}");
}

#[test]
fn tail_stays_within_the_limit() {
    let dir = tempfile::tempdir().unwrap();
    for count in [1200, 1500, 1900] {
        let line = format!("yes 12345678901234567890123456789 | head -n {count}");
        let out = binary()
            .env("TMPDIR", dir.path())
            .args(["sh", "--tail", "950", &line])
            .output()
            .unwrap();
        // The heading, the note and the last line come on top.
        assert!(out.stdout.len() < 24_500, "{count}: {}", out.stdout.len());
    }
}

#[test]
fn run_uses_the_given_width() {
    // Each job fails if the other one is running at the same time.
    let dir = tempfile::tempdir().unwrap();
    let lock = dir.path().join("lock");
    let line = format!("mkdir {0} && /bin/sleep 0.05 && rmdir {0}", lock.display());
    assert_eq!(
        together(&["sh", "--jobs", "1", &line, &line, &line]).0,
        Some(0)
    );
}

#[test]
fn run_stops_its_jobs_when_it_is_stopped() {
    let mut child = binary()
        .args([
            "sh",
            "--jobs",
            "2",
            "echo $$",
            "echo $$; exec /bin/sleep 60",
        ])
        .env("TMPDIR", "/tmp")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut line = String::new();
    output.read_line(&mut line).unwrap();
    // SAFETY: Our own live, unreaped child.
    assert_eq!(unsafe { libc::kill(child.id() as i32, libc::SIGTERM) }, 0);
    // The end of the pipe and the exit prove that nothing waited for the long job.
    assert_eq!(child.wait().unwrap().code(), Some(2));
}

#[test]
fn jobs_before_run_or_sh_preserves_order_and_failure() {
    for args in [
        &["--jobs", "2", "run", "echo", "first", ":::", "false"][..],
        &["--jobs", "2", "sh", "echo first", "exit 1"],
    ] {
        let (code, text) = together(args);
        assert_eq!(code, Some(1));
        let rows = lines(&text);
        assert!(rows[0].starts_with("== 1/2 exit 0: "));
        assert_eq!(rows[1], "first");
        assert!(rows[2].starts_with("== 2/2 exit 1: "));
    }
}

#[test]
fn run_refuses_what_it_does_not_know() {
    for args in [
        &["run"][..],
        &["run", "true", ":::"],
        &["run", "--job", "2", "true"],
        &["sh", "--jobs", "0", "true"],
        &["--jobs", "101", "run", "true"],
        &["--jobs", "2", "sh", "--jobs", "4", "true"],
    ] {
        let out = binary().args(args).output().unwrap();
        assert_eq!(out.status.code(), Some(2));
        assert!(out.stdout.is_empty() && String::from_utf8_lossy(&out.stderr).contains("usage:"));
    }
}

/// Whoever closes a descriptor or stops reading gets a normal end, no crash.
#[test]
fn closed_descriptors_and_a_reader_that_left_are_harmless() {
    let program = binary().get_program().to_owned();
    let shell = |script: &str| {
        let out = Command::new("/bin/bash")
            .args(["-c", script, "bash"])
            .arg(&program)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("LC_ALL", "C")
            .output()
            .unwrap();
        (
            out.status.code(),
            String::from_utf8_lossy(&out.stdout).into_owned(),
        )
    };
    // A child gets the normal signal back: `yes` has to end with its reader.
    let (code, text) = shell("\"$1\" sh 'yes | head -n 1' 'kill -PIPE $$'");
    assert_eq!(code, Some(141), "{text}");
    assert!(text.contains("\ny\n") && text.contains("signal 13"), "{text}");
    // Whatever is closed, the job runs, its output stays complete and nothing lands in a file of ours.
    let job = "sh 'echo one; echo two >&2; seq 40000'";
    let (_, want) = shell(&format!("\"$1\" {job} | grep -c ."));
    for closed in ["<&-", "2>&-", "<&- 2>&-"] {
        let (code, text) = shell(&format!("\"$1\" {job} {closed} | grep -c ."));
        assert_eq!((code, &text), (Some(0), &want), "{closed}");
    }
    assert_eq!(shell(&format!("\"$1\" {job} >&-; echo $?")).1, "0\n");
    // The reader leaves: an error, no signal, so the jobs are cleaned up.
    let gone = || std::io::pipe().unwrap().1;
    let status = binary().args(["run", "true"]).stdout(gone()).status();
    assert_eq!(status.unwrap().code(), Some(2));
    // Not even the error message has a reader.
    let status = binary().arg("--unknown").stderr(gone()).status();
    assert_eq!(status.unwrap().code(), Some(2));
}

/// The loader needs about 50,000 instructions for each imported function, src/start.rs far fewer.
#[test]
#[cfg(target_arch = "aarch64")]
fn starts_with_few_imports() {
    let program = binary().get_program().to_owned();
    let out = Command::new("/usr/bin/nm")
        .args(["-arch", "arm64", "-u"])
        .arg(program)
        .output()
        .unwrap();
    assert!(out.status.success());
    let known = "__DefaultRuneLocale ___stack_chk_guard ___stderrp __exit _dlopen _dlsym \
                 _mprotect _write dyld_stub_binder __tlv_bootstrap";
    let names = String::from_utf8(out.stdout).unwrap();
    let new: Vec<_> = names
        .split_whitespace()
        .filter(|n| !known.split_whitespace().any(|k| k == *n))
        .collect();
    assert!(new.is_empty(), "add these to src/start.rs: {new:?}");
}

#[test]
#[ignore = "requires the installed JCore library"]
fn queued_reads_preserve_ids_failures_and_dependencies() {
    let mut file = tempfile::NamedTempFile::new().unwrap();
    for req in [
        json!({"op":"read","id":1,"reads":[["head","-n","1","Cargo.toml"]]}),
        json!({"op":"read","id":2,"reads":[["cat","../Exec.rs"]]}),
        json!({"op":"read","id":3,"reads":[["wc","-l","Cargo.toml"]]}),
        json!({"op":"read","id":4,"reads":[["cat","Cargo.toml"]],"after":[2]}),
        json!({"op":"read","id":5,"reads":[["head","Cargo.toml"]],"after":[3]}),
    ] {
        writeln!(file, "{req}").unwrap();
    }
    let out = binary()
        .env("HOME", env::var_os("HOME").unwrap())
        .stdin(file.reopen().unwrap())
        .output()
        .unwrap();
    assert!(out.status.success());
    let done: Vec<Value> = out
        .stdout
        .lines()
        .map(|s| serde_json::from_str::<Value>(&s.unwrap()).unwrap())
        .filter(|e| e["event"] == "done")
        .collect();
    assert_eq!(done.len(), 5);
    for (i, e) in done.iter().enumerate() {
        assert_eq!(e["id"], i + 1);
        assert_eq!(e["ok"], i % 2 == 0);
        if i != 3 {
            assert_eq!(e["reply"]["id"], i + 1);
        }
    }
    let wire = std::str::from_utf8(&out.stdout).unwrap();
    assert!(wire.lines().any(|line| line
        == r#"{"event":"done","id":1,"ok":true,"reply":{"id":1,"results":[{"out":"[package]\n","status":0}]}}"#));
    assert_eq!(done[3]["error"], "dependency failed");
}

#[test]
fn queued_events_precede_errors_and_cancellations_in_one_read() {
    let mut file = tempfile::NamedTempFile::new().unwrap();
    for request in [
        json!({"op":"run","id":1,"argv":["/bin/false"]}),
        json!({"op":"run","id":2,"argv":["/bin/false"]}),
        json!({"op":"run","id":2,"argv":["/bin/false"]}),
        json!({"op":"cancel","id":1}),
        json!({"op":"run","id":3,"argv":["/bin/false"]}),
        json!({"op":"cancel","id":2}),
        json!({"op":"cancel","id":3}),
    ] {
        writeln!(file, "{request}").unwrap();
    }
    let out = binary().stdin(file.reopen().unwrap()).output().unwrap();
    assert!(out.status.success());
    let events: Vec<_> = out
        .stdout
        .lines()
        .skip(1)
        .map(|s| {
            let row: Value = serde_json::from_str(&s.unwrap()).unwrap();
            json!([row["event"], row["id"]])
        })
        .collect();
    assert_eq!(
        json!(events),
        json!([
            ["queued", 1],
            ["queued", 2],
            ["error", 2],
            ["done", 1],
            ["queued", 3],
            ["done", 2],
            ["done", 3]
        ])
    );
}

#[test]
fn version_does_not_start_a_session() {
    let out = binary().arg("--version").output().unwrap();
    assert!(out.status.success() && out.stderr.is_empty());
    assert_eq!(
        out.stdout,
        concat!("jterm-jobs ", env!("CARGO_PKG_VERSION"), "\n").as_bytes()
    );
}
