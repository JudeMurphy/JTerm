//! Launch identical argv through direct, wrapper and PTY routes from the checkout.
use std::{
    fs,
    io::{self, Read, Write},
    os::unix::process::ExitStatusExt,
    process::{Command, ExitStatus, Stdio},
    sync::Barrier,
    thread,
    time::{Duration, Instant},
};

// Darwin's 64-bit struct rusage starts with two timevals and 14 longs.
#[repr(C)]
#[derive(Default)]
struct Timeval {
    sec: i64,
    usec: i32,
}

#[repr(C)]
#[derive(Default)]
struct Usage {
    time: [Timeval; 2],
    max_rss: i64,
    rest: [i64; 13],
}

unsafe extern "C" {
    fn wait4(pid: i32, status: &mut i32, options: i32, usage: &mut Usage) -> i32;
}

struct Sample {
    start: Instant,
    end: Instant,
    cpu: f64,
    rss: i64,
}

const ROUTES: [(&str, &[&str]); 5] = [
    ("direct", &[]),
    ("jterm-exec", &[".build/jterm-exec"]),
    ("env", &["/usr/bin/env"]),
    ("zsh", &["/bin/zsh", "-f", "-c", r#"exec "$@""#, "runner"]),
    ("script", &["/usr/bin/script", "-q", "/dev/null"]),
];

fn sample(route: &[&str], args: &[&str], expected: &[u8], gate: &Barrier) -> io::Result<Sample> {
    let mut argv = route.iter().chain(args);
    let mut cmd = Command::new(argv.next().unwrap());
    cmd.args(argv)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("LC_ALL", "C")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped());
    let mut output = Vec::with_capacity(expected.len());
    gate.wait();
    let start = Instant::now();
    // Keep stdin open on every route. An early EOF makes script echo a control-D.
    let mut child = cmd.spawn()?;
    let read = child.stdout.take().unwrap().read_to_end(&mut output);
    let mut usage = Usage::default();
    let mut status = 0;
    // SAFETY: only this worker owns and reaps this child, with writable results.
    while unsafe { wait4(child.id() as i32, &mut status, 0, &mut usage) } < 0 {
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
    let end = Instant::now();
    read?;
    let status = ExitStatus::from_raw(status);
    if !status.success() || output != expected {
        return Err(io::Error::other(format!(
            "{cmd:?}: {status}, {} bytes, expected {}",
            output.len(),
            expected.len()
        )));
    }
    Ok(Sample {
        start,
        end,
        cpu: usage
            .time
            .iter()
            .map(|t| t.sec as f64 + t.usec as f64 * 1e-6)
            .sum(),
        rss: usage.max_rss,
    })
}

#[derive(Default)]
struct Stats {
    latencies: Vec<Duration>,
    wall: Duration,
    cpu: f64,
    rss: i64,
}

impl Stats {
    fn add(&mut self, rows: Vec<Sample>) {
        self.wall +=
            rows.iter().map(|s| s.end).max().unwrap() - rows.iter().map(|s| s.start).min().unwrap();
        for row in rows {
            self.latencies.push(row.end - row.start);
            self.cpu += row.cpu;
            self.rss = self.rss.max(row.rss);
        }
    }

    fn report(mut self, name: &str, route: &str, jobs: usize) {
        let n = self.latencies.len();
        self.latencies.sort_unstable();
        let ms = |i: usize| self.latencies[i].as_secs_f64() * 1000.;
        let wall = self.wall.as_secs_f64();
        println!(
            "{name},{route},{jobs},{n},{wall:.6},{:.3},{:.4},{:.4},{:.4},{:.4},{}",
            n as f64 / wall,
            (ms((n - 1) / 2) + ms(n / 2)) / 2.,
            ms((n * 95).div_ceil(100) - 1),
            self.cpu * 1000. / n as f64,
            self.cpu / wall,
            self.rss,
        );
    }
}

fn measure(name: &str, args: &[&str], expected: &[u8]) -> io::Result<()> {
    for jobs in [1, 8, 16, 30] {
        let mut stats = ROUTES.map(|_| Some(Stats::default()));
        let rounds = if jobs == 1 { 25 } else { 10 };
        for round in 0..=rounds {
            // Rotate so each route occupies every position equally after warm-up.
            for index in 0..ROUTES.len() {
                let slot = (index + round) % ROUTES.len();
                let (label, route) = ROUTES[slot];
                let Some(totals) = &mut stats[slot] else {
                    continue;
                };
                let gate = Barrier::new(jobs);
                let rows = thread::scope(|scope| {
                    let workers: Vec<_> = (0..jobs)
                        .map(|_| scope.spawn(|| sample(route, args, expected, &gate)))
                        .collect();
                    workers
                        .into_iter()
                        .map(|w| w.join().unwrap())
                        .collect::<io::Result<Vec<_>>>()
                });
                match rows {
                    Ok(rows) if round > 0 => totals.add(rows),
                    Ok(_) => (),
                    // script can fail to allocate concurrent PTYs. Discard the
                    // entire comparison cell, never just the failed launch.
                    Err(e) if label == "script" => {
                        eprintln!("{name} at {jobs} jobs, script unavailable: {e}");
                        stats[slot] = None;
                    }
                    Err(e) => return Err(e),
                }
            }
        }
        for ((route, _), totals) in ROUTES.into_iter().zip(stats) {
            if let Some(totals) = totals {
                totals.report(name, route, jobs);
            } else {
                println!("{name},{route},{jobs},0,,,,,,,");
            }
        }
    }
    Ok(())
}

fn main() -> io::Result<()> {
    println!(
        "case,route,jobs,samples,wall_s,per_s,p50_ms,p95_ms,mean_cpu_ms,busy_cores,peak_rss_bytes"
    );
    measure("startup", &["/usr/bin/true"], b"")?;
    measure(
        "inspect",
        &[
            "/bin/sh",
            "-c",
            r#"test -f Engine.rs && grep -q literal_pattern Engine.rs &&
               line=$(sed -n '/^pub .* fn literal_pattern(/p' Engine.rs) && printf '%s' "$line""#,
        ],
        b"pub unsafe extern \"C\" fn literal_pattern(",
    )?;
    // CR-delimited progress survives PTY output processing byte for byte.
    let data = b"\x1b[32mcompiled src/main.rs\x1b[0m\r".repeat(32768);
    let file = format!(".build/agent-{}.log", std::process::id());
    let mut fixture = fs::File::create_new(&file)?;
    let result = fixture
        .write_all(&data)
        .and_then(|_| measure("stream", &["/bin/cat", &file], &data));
    fs::remove_file(file)?;
    result
}
