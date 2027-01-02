//! Exercise the shipped universal command under the host runner's permissions.
use std::{
    ffi::OsStr,
    fs,
    io::{BufRead, BufReader, Read, Write},
    os::unix::{
        ffi::OsStrExt,
        fs::PermissionsExt,
        process::{CommandExt, ExitStatusExt},
    },
    process::{Command, Stdio},
    thread,
};

fn launcher() -> Command {
    let mut cmd = Command::new(fs::canonicalize(".build/jterm-exec").unwrap());
    cmd.env_clear().env("LC_ALL", "C");
    cmd
}

#[test]
fn argv_is_uninterpreted_including_invalid_utf8() {
    let argv = ["", "-n", "$(echo no)", "*", "'\"\n ;\\", "🖥️"];
    let raw = OsStr::from_bytes(b"a\xffb");
    let output = launcher()
        .args(["/usr/bin/printf", "<%s>"])
        .args(argv)
        .arg(raw)
        .output()
        .unwrap();
    assert!(output.status.success() && output.stderr.is_empty());
    let mut expected: Vec<_> = argv
        .iter()
        .flat_map(|arg| format!("<{arg}>").into_bytes())
        .collect();
    expected.extend_from_slice(b"<a\xffb>");
    assert_eq!(output.stdout, expected);
}

#[test]
fn cwd_pid_and_streams_survive_exec() {
    let mut cmd = launcher();
    let child = cmd
        .current_dir("Tests")
        .env("PROBE", "keep this")
        .args([
            "/bin/sh",
            "-c",
            r#"
            test -f Exec.rs && ! test -t 0 && ! test -t 1 && ! test -t 2 || exit 1
            printf '%s %s' "$$" "$PROBE"
            printf '\033[31merror\000\377' >&2
            exit 43"#,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let pid = child.id();
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(43));
    assert_eq!(output.stdout, format!("{pid} keep this").as_bytes());
    assert_eq!(output.stderr, b"\x1b[31merror\0\xff");
}

#[test]
fn signals_and_environment_match_direct_launch() {
    let env = launcher()
        .env("X", "one\ntwo")
        .arg("/usr/bin/env")
        .output()
        .unwrap();
    assert!(env.status.success());
    assert_eq!(env.stdout, b"LC_ALL=C\nX=one\ntwo\n");
    for (signal, number) in [("TERM", 15), ("PIPE", 13)] {
        let result = launcher()
            .args(["/bin/sh", "-c", &format!("kill -{signal} $$; exit 0")])
            .status()
            .unwrap();
        assert_eq!(result.signal(), Some(number));
    }
}

#[test]
fn repeated_binary_requests_do_not_wait_for_eof() {
    let mut child = launcher()
        .arg("/bin/cat")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = child.stdout.take().unwrap();
    for tag in 0..32 {
        let request = [tag, 0, 0xff, b'\r', 0x1b, b'\n'];
        input.write_all(&request).unwrap();
        let mut reply = [0; 6];
        output.read_exact(&mut reply).unwrap();
        assert_eq!(reply, request);
    }
    drop(input);
    assert!(child.wait().unwrap().success());
}

#[test]
#[ignore = "set JUTILS_AGENT and JBASH to the absolute paths of trusted local builds"]
fn persistent_worker_through_jbash() {
    let worker = std::env::var_os("JUTILS_AGENT").unwrap();
    let shell = std::env::var_os("JBASH").unwrap();
    let mut child = launcher()
        .arg(shell)
        .args(["-c", r#"exec "$1""#, "inspect"])
        .arg(worker)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut replies = BufReader::new(child.stdout.take().unwrap());
    for (id, path) in [(1, "Engine.rs"), (2, "Makefile")] {
        writeln!(
            input,
            r#"{{"id":{id},"reads":[["head","-n","1","{path}"]]}}"#
        )
        .unwrap();
        let mut answer = String::new();
        replies.read_line(&mut answer).unwrap();
        let file = fs::read_to_string(path).unwrap();
        assert!(answer.contains(file.lines().next().unwrap()), "{answer:?}");
        assert!(answer.contains(&format!(r#""id":{id}"#)), "{answer:?}");
        assert!(answer.contains(r#""status":0"#), "{answer:?}");
    }
    drop(input);
    assert!(child.wait().unwrap().success());
}

#[test]
#[ignore = "set JUTILS_AGENT to the absolute path of a trusted local build"]
fn grid_inspection_preserves_mcp_frames() {
    fn inspect(command: &mut Command) -> String {
        let mut child = command
            .args(["--mcp", "--root", "."])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(br#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"grid","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"jutils_read","arguments":{"reads":[["head","-1","Benchmarks/Grid.m"],["rg","-nF","-m","1","VTERM_TRACKED_ROWS","Renderer.m"],["head","-1","Benchmarks/rows.py"],["rg","-nF","-m","1","history-step","Benchmarks/grid.py"],["rg","-nF","-m","1","sb_pushpacked_prefix","Terminal.c"],["rg","-n","-m","2","shortHistory|mixedHistory","Tests.c"],["preview","rg","80","-n","-m","2","reserveRefill|quietUntil","Session.m"],["preview","rg","80","-n","-m","1","maxReaders","bench/Reader.m"]]}}}
"#).unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success() && output.stderr.is_empty());
        String::from_utf8(output.stdout).unwrap()
    }
    let worker = std::env::var_os("JUTILS_AGENT").unwrap();
    let direct = inspect(Command::new(&worker).env_clear().env("LC_ALL", "C"));
    assert_eq!(inspect(launcher().arg(worker)), direct);
    assert_eq!(direct.lines().count(), 2);
    assert!(direct.contains("Measure CPU grid assembly") && direct.contains("VTERM_TRACKED_ROWS"));
    assert!(direct.contains("Compare two Parser.c builds") && direct.contains("history-step"));
    assert!(direct.contains("sb_pushpacked_prefix=pushPacked"));
    assert!(direct.contains("void shortHistory") && direct.contains("void mixedHistory"));
    assert!(direct.contains("reserveRefill") && direct.contains("quietUntil"));
    assert!(direct.contains("maxReaders = 40"));
    assert_eq!(direct.matches(r#"\"status\":0"#).count(), 8);
}

#[test]
fn invalid_programs_never_fall_back_to_shell_or_path() {
    for (args, expected) in [
        (&[][..], 2),
        (&["true"], 2),
        (&["./.build/jterm-exec"], 2),
        (&["/usr/bin/no-jterm-such-command"], 127),
        (&["/usr/bin/true/nope"], 127),
        (&["/"], 126),
    ] {
        let out = launcher().args(args).output().unwrap();
        assert_eq!(out.status.code(), Some(expected), "{args:?}");
        assert!(out.stdout.is_empty() && !out.stderr.is_empty());
    }
    let path = std::env::current_dir()
        .unwrap()
        .join(".build")
        .join(format!("no shebang-{}", std::process::id()));
    let mut file = fs::File::create_new(&path).unwrap();
    file.write_all(b"echo unexpected-shell\n").unwrap();
    file.set_permissions(fs::Permissions::from_mode(0o700))
        .unwrap();
    drop(file);
    let out = launcher().arg(&path).output().unwrap();
    fs::remove_file(path).unwrap();
    assert_eq!(out.status.code(), Some(126));
    assert!(out.stdout.is_empty() && !out.stderr.is_empty());
}

#[test]
fn closed_input_stays_closed() {
    unsafe extern "C" {
        fn close(fd: i32) -> i32;
    }
    let mut cmd = launcher();
    cmd.args(["/bin/test", "!", "-e", "/dev/fd/0"])
        .stdin(Stdio::null());
    // SAFETY: close only the child's input using an async-signal-safe call.
    unsafe {
        cmd.pre_exec(|| {
            if close(0) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    assert!(cmd.status().unwrap().success());
}

#[test]
fn independent_concurrent_clients() {
    thread::scope(|scope| {
        for i in 0..32 {
            scope.spawn(move || {
                let tag = i.to_string();
                let out = launcher()
                    .env("TAG", &tag)
                    .args(["/bin/sh", "-c", r#"printf %s "$TAG"; exit "$TAG""#])
                    .output()
                    .unwrap();
                assert_eq!(out.status.code(), Some(i));
                assert_eq!(out.stdout, tag.as_bytes());
                assert!(out.stderr.is_empty());
            });
        }
    });
}

#[test]
fn version_does_not_require_a_program() {
    let out = launcher().arg("--version").output().unwrap();
    assert!(out.status.success() && out.stderr.is_empty());
    let version = std::str::from_utf8(&out.stdout).unwrap().trim_end();
    let number = version.strip_prefix("jterm-exec ").unwrap();
    assert!(include_str!("../Info.plist").contains(&format!(
        "<key>CFBundleShortVersionString</key><string>{number}</string>"
    )));
}
