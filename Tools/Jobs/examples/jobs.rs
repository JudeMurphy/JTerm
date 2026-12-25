//! Repeated waves of independent, identical first-line reads. Check every result.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::process::ExitStatusExt,
    path::PathBuf,
    process::{Child, Command, ExitStatus, Stdio},
    sync::Barrier,
    thread,
    time::{Duration, Instant},
};

#[derive(Default)]
struct Usage {
    cpu: f64,
    peak: i64,
}

impl Usage {
    fn wait(&mut self, child: Child) {
        let mut status = 0;
        // SAFETY: reap only this child and inspect rusage only after a successful wait.
        let usage = unsafe {
            let mut usage = std::mem::zeroed();
            while libc::wait4(child.id() as _, &mut status, 0, &mut usage) < 0 {
                assert_eq!(
                    io::Error::last_os_error().kind(),
                    io::ErrorKind::Interrupted
                );
            }
            usage
        };
        assert!(ExitStatus::from_raw(status).success());
        for t in [usage.ru_utime, usage.ru_stime] {
            self.cpu += t.tv_sec as f64 + t.tv_usec as f64 * 1e-6;
        }
        self.peak = self.peak.max(usage.ru_maxrss);
    }
}

#[derive(Default)]
struct Stats {
    usage: Usage,
    wall: Duration,
    first: Vec<Duration>,
    warm: Vec<Duration>,
}
impl Stats {
    fn wave(&mut self, i: usize, d: Duration) {
        if i == 0 {
            self.first.push(d)
        } else {
            self.warm.push(d)
        }
    }
    fn report(mut self, name: &str, n: usize) {
        self.warm.sort_unstable();
        self.first.sort_unstable();
        let requests = (self.first.len() + self.warm.len()) * n;
        let ms =
            |v: &[Duration], p: usize| v[(v.len() * p).div_ceil(100) - 1].as_secs_f64() * 1000.;
        println!(
            "{name},{n},{requests},{:.6},{:.2},{:.3},{:.3},{:.3},{:.5},{:.4},{:.3}",
            self.wall.as_secs_f64(),
            requests as f64 / self.wall.as_secs_f64(),
            ms(&self.first, 50),
            ms(&self.warm, 50),
            ms(&self.warm, 95),
            self.usage.cpu * 1000. / requests as f64,
            self.usage.cpu / self.wall.as_secs_f64(),
            self.usage.peak as f64 / 1048576.
        );
    }
}

fn direct(stats: &mut Stats, n: usize, waves: usize, expected: &[u8]) {
    let gate = Barrier::new(n + 1);
    thread::scope(|s| {
        let mut handles = Vec::with_capacity(n);
        for _ in 0..n {
            handles.push(s.spawn(|| {
                let mut usage = Usage::default();
                for _ in 0..waves {
                    gate.wait();
                    let mut child = Command::new("/usr/bin/head")
                        .args(["-n", "1", "Engine.rs"])
                        .stdin(Stdio::null())
                        .stdout(Stdio::piped())
                        .stderr(Stdio::piped())
                        .spawn()
                        .expect("spawn head");
                    let mut output = Vec::new();
                    child
                        .stdout
                        .take()
                        .unwrap()
                        .read_to_end(&mut output)
                        .unwrap();
                    let mut error = Vec::new();
                    child
                        .stderr
                        .take()
                        .unwrap()
                        .read_to_end(&mut error)
                        .unwrap();
                    usage.wait(child);
                    assert!(error.is_empty(), "unexpected head stderr: {error:?}");
                    assert_eq!(output, expected);
                    gate.wait();
                }
                usage
            }));
        }
        let started = Instant::now();
        for wave in 0..waves {
            let begin = Instant::now();
            gate.wait();
            gate.wait();
            stats.wave(wave, begin.elapsed());
        }
        stats.wall += started.elapsed();
        for handle in handles {
            let usage = handle.join().unwrap();
            stats.usage.cpu += usage.cpu;
            stats.usage.peak = stats.usage.peak.max(usage.peak);
        }
    });
}

fn jobs(stats: &mut Stats, n: usize, waves: usize, expected: &[u8], library: Option<&PathBuf>) {
    let mut command = Command::new(".build/jterm-jobs");
    command
        .arg("--jobs")
        .arg(n.to_string())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped());
    if let Some(path) = library {
        command.arg("--jcore").arg(path);
    }
    let started = Instant::now();
    let mut runner = command.spawn().unwrap();
    let mut tx = runner.stdin.take().unwrap();
    let mut rx = BufReader::new(runner.stdout.take().unwrap());
    let mut line = String::new();
    let mut event = || {
        line.clear();
        assert!(rx.read_line(&mut line).unwrap() > 0);
        serde_json::from_str::<Value>(&line).unwrap()
    };
    assert_eq!(event()["event"], "ready");
    for wave in 0..waves {
        let begin = if wave == 0 { started } else { Instant::now() };
        let base = n * wave + 1;
        let mut req = Vec::new();
        let mut seen = vec![false; n];
        let mut bytes = vec![Vec::new(); n];
        for id in base..base + n {
            let row = if library.is_some() {
                json!({"op":"read","id":id,"reads":[["head","-n","1","Engine.rs"]]})
            } else {
                json!({"op":"run","id":id,"argv":["/usr/bin/head","-n","1","Engine.rs"]})
            };
            serde_json::to_writer(&mut req, &row).unwrap();
            req.push(b'\n');
        }
        tx.write_all(&req).unwrap();
        let mut count = 0;
        while count < n {
            let row = event();
            let i = row["id"].as_u64().unwrap() as usize - base;
            match row["event"].as_str().unwrap() {
                "queued" | "started" => {}
                "output" => {
                    assert_eq!(row["stream"], "stdout");
                    if let Some(text) = row["text"].as_str() {
                        bytes[i].extend_from_slice(text.as_bytes());
                    } else {
                        bytes[i].extend(STANDARD.decode(row["base64"].as_str().unwrap()).unwrap());
                    }
                }
                "done" => {
                    assert!(!seen[i] && row["ok"] == true, "{row}");
                    if library.is_some() {
                        assert_eq!(
                            row["reply"]["results"][0]["out"]
                                .as_str()
                                .unwrap()
                                .as_bytes(),
                            expected
                        )
                    } else {
                        assert_eq!(bytes[i], expected)
                    }
                    count += 1;
                    seen[i] = true;
                }
                _ => panic!("{row}"),
            }
        }
        stats.wave(wave, begin.elapsed());
    }
    drop(tx);
    stats.usage.wait(runner);
    stats.wall += started.elapsed();
}

fn main() {
    let lib = PathBuf::from(env::var_os("JCORE").expect("JCORE absolute path"));
    let first = fs::read("Engine.rs").unwrap();
    let expected = first.split_inclusive(|b| *b == b'\n').next().unwrap();
    println!(
        "route,jobs,requests,wall_s,requests_s,first_wave_p50_ms,warm_wave_p50_ms,warm_wave_p95_ms,cpu_ms_per_request,busy_cores,peak_mib"
    );
    for n in [1, 8, 16, 30, 100] {
        let waves = 4.max(24usize.div_ceil(n));
        let mut stats: [Stats; 3] = Default::default();
        for batch in 0..6 {
            for i in 0..3 {
                let k = (i + batch) % 3;
                if k == 0 {
                    direct(&mut stats[k], n, waves, expected)
                } else {
                    jobs(&mut stats[k], n, waves, expected, (k == 2).then_some(&lib))
                }
            }
        }
        for (result, name) in stats.into_iter().zip(["direct", "jobs", "jcore"]) {
            result.report(name, n)
        }
    }
}
