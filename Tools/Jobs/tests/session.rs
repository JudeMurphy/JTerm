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
        let mut child = binary()
            .args(args)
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
                stream.extend_from_slice(&data(&e));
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
    let mut c = Client::open(&[]);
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

#[cfg(target_os = "macos")]
#[test]
fn wrong_abi_is_rejected_before_initializers_run() {
    let home = tempfile::tempdir().unwrap();
    let source = home.path().join("wrong.c");
    let library = home.path().join("libjcore.dylib");
    fs::write(
        &source,
        r#"
        #include <unistd.h>
        __attribute__((constructor)) static void init(void) { _exit(77); }
        void jcore_open_v1(void) {}
        void jcore_read_v1(void) {}
        void jcore_free_v1(void) {}
        #ifdef DATA_EXPORT
        int jcore_close_v1 = 1;
        #else
        void jcore_close_v10(void) {}
        #endif
    "#,
    )
    .unwrap();
    for case in ["-DMISSING_EXPORT", "-DDATA_EXPORT"] {
        assert!(
            std::process::Command::new("/usr/bin/cc")
                .args(["-dynamiclib", case])
                .arg(&source)
                .arg("-o")
                .arg(&library)
                .status()
                .unwrap()
                .success()
        );
        let output = binary().arg("--jcore").arg(&library).output().unwrap();
        assert_eq!(output.status.code(), Some(2), "{output:?}");
        assert!(output.stdout.is_empty());
        assert!(String::from_utf8_lossy(&output.stderr).contains("ABI v1"));
    }
}
