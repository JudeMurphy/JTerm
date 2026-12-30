//! Several commands at once: plain text with `run` and `sh`, or a JSONL session on stdin.
mod core;
mod queue;
mod run;
#[cfg(target_arch = "aarch64")]
mod start;
use crate::{
    core::Core,
    queue::{Event, Queue},
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, VecDeque},
    env,
    fs::{File, Permissions},
    io::{self, Read, Write},
    os::fd::{AsRawFd, OwnedFd},
    os::unix::{
        fs::{OpenOptionsExt, PermissionsExt},
        process::{CommandExt, ExitStatusExt},
    },
    path::{Path, PathBuf},
    process::{Child, Command, ExitCode, Stdio},
    time::Instant,
};

/// Runs before everything else in the program.
#[cfg(target_arch = "aarch64")]
#[used]
#[unsafe(link_section = "__DATA,__mod_init_func")]
static FIND: extern "C" fn() = {
    extern "C" fn find() {
        start::find_functions();
    }
    find
};

const FRAME: usize = 64 * 1024;
const STREAMS: [&str; 2] = ["stdout", "stderr"];
const USAGE: &str = "usage: jterm-jobs [--jobs 1..100] [--logs /absolute/dir [--preview BYTES]] [--no-jcore | --jcore /absolute/libjcore.dylib]";

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase", deny_unknown_fields)]
enum Request {
    Run {
        id: u32,
        argv: Vec<String>,
        #[serde(default)]
        after: Vec<u32>,
    },
    Read {
        id: u32,
        reads: Value,
        #[serde(default)]
        after: Vec<u32>,
    },
    Cancel {
        id: u32,
    },
}

struct Task {
    id: u32,
    after: Vec<u32>,
    work: Work,
}
enum Work {
    Run(Vec<String>),
    Read(Value),
}

// Serialize text directly from the read buffer. Preserve arbitrary bytes when
// a chunk splits a code point or contains non-UTF-8 data.
#[derive(Serialize)]
struct Output<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    base64: Option<String>,
    event: &'static str,
    id: u32,
    offset: u64,
    stream: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    text: Option<&'a str>,
}

struct Job {
    child: Child,
    pipes: [Option<File>; 2],
    logs: [Option<File>; 2],
    bytes: [u64; 2],
    start: Instant,
    canceled: bool,
    reaped: bool,
}

impl Job {
    fn launch(
        root: Option<&Path>,
        merged: bool,
        queue: &Queue,
        id: u32,
        argv: &[String],
    ) -> io::Result<Self> {
        let mut logs = [None, None];
        if let Some(root) = root {
            for (stream, log) in STREAMS.iter().zip(&mut logs) {
                *log = Some(
                    File::options()
                        .write(true)
                        .create_new(true)
                        .mode(0o600)
                        .open(root.join(format!("{id}.{stream}")))?,
                );
            }
        }
        let start = Instant::now();
        let mut command = Command::new(&argv[0]);
        command
            .args(&argv[1..])
            .process_group(0)
            .stdin(Stdio::null());
        let mut shared = None;
        if merged {
            // One pipe keeps stdout and stderr in the order they were written.
            let (reader, writer) = io::pipe()?;
            command.stdout(writer.try_clone()?).stderr(writer);
            shared = Some(OwnedFd::from(reader));
        } else {
            command.stdout(Stdio::piped()).stderr(Stdio::piped());
        }
        let mut child = command.spawn()?;
        // The command still holds write ends, which would hide the end of the output.
        drop(command);
        let pipes = [
            shared.or_else(|| child.stdout.take().map(OwnedFd::from)),
            child.stderr.take().map(OwnedFd::from),
        ];
        let job = Self {
            child,
            pipes: pipes.map(|p| p.map(File::from)),
            logs,
            bytes: [0; 2],
            start,
            canceled: false,
            reaped: false,
        };
        queue.watch(
            job.pipes[0].as_ref().unwrap().as_raw_fd(),
            job.pipes[1].as_ref().map(AsRawFd::as_raw_fd),
            id,
        )?;
        Ok(job)
    }

    fn cancel(&mut self) -> io::Result<()> {
        // SAFETY: We created this process group. Only this loop reaps its leader,
        // after both output pipes close. Never signal a recycled process ID.
        if unsafe { libc::killpg(self.child.id() as i32, libc::SIGKILL) } != 0 {
            let err = io::Error::last_os_error();
            if err.raw_os_error() != Some(libc::ESRCH) {
                return Err(err);
            }
        }
        self.canceled = true;
        Ok(())
    }

    fn drain(
        &mut self,
        id: u32,
        stream: usize,
        limit: u64,
        chunk: &mut [u8],
        frame: &mut Vec<u8>,
    ) -> io::Result<()> {
        let n = self.pipes[stream].as_mut().unwrap().read(chunk)?;
        if n == 0 {
            self.pipes[stream] = None;
            return Ok(());
        }
        if let Some(log) = &mut self.logs[stream] {
            log.write_all(&chunk[..n])?;
        }
        let offset = self.bytes[stream];
        self.bytes[stream] += n as u64;
        let send = n.min(limit.saturating_sub(offset) as usize);
        if send > 0 {
            let part = &chunk[..send];
            let text = std::str::from_utf8(part).ok();
            frame.clear();
            serde_json::to_writer(
                &mut *frame,
                &Output {
                    base64: text.is_none().then(|| STANDARD.encode(part)),
                    event: "output",
                    id,
                    offset,
                    stream: STREAMS[stream],
                    text,
                },
            )?;
            write_frame(frame)?;
        }
        Ok(())
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        if !self.reaped {
            let _ = self.cancel();
            let _ = self.child.kill();
            // During shutdown the event loop no longer services SIGCHLD. Wait
            // without reaping so the final sweep cannot hit a recycled group.
            let mut info = std::mem::MaybeUninit::uninit();
            // SAFETY: waitid writes one siginfo and only targets our child.
            if unsafe {
                libc::waitid(
                    libc::P_PID,
                    self.child.id(),
                    info.as_mut_ptr(),
                    libc::WEXITED | libc::WNOWAIT,
                )
            } == 0
            {
                let _ = self.cancel();
            }
            let _ = self.child.wait();
        }
    }
}

fn emit(value: impl Serialize) -> io::Result<()> {
    write_frame(&mut serde_json::to_vec(&value)?)
}

fn write_frame(buf: &mut Vec<u8>) -> io::Result<()> {
    buf.push(b'\n');
    write_all(buf)
}

fn write_all(mut pending: &[u8]) -> io::Result<()> {
    // Write one frame directly. write_all retries EINTR unconditionally,
    // blocking shutdown if the event pipe is full and its reader is stuck.
    while !pending.is_empty() {
        if queue::stopping() {
            return Err(io::Error::other("interrupted"));
        }
        // SAFETY: pending is live for the write. Only this loop writes stdout.
        let n = unsafe { libc::write(1, pending.as_ptr().cast(), pending.len()) };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        if n == 0 {
            return Err(io::ErrorKind::WriteZero.into());
        }
        pending = &pending[n as usize..];
    }
    Ok(())
}

fn reject(id: Option<u32>, error: impl ToString) -> io::Result<()> {
    emit(json!({"event":"error","id":id,"error":error.to_string()}))
}

fn usage() -> String {
    format!("{USAGE}\n{}", run::USAGE)
}

struct Config {
    capacity: usize,
    logs: Option<PathBuf>,
    preview: u64,
    core: Option<Core>,
}

impl Config {
    fn parse() -> io::Result<Self> {
        let mut cli = env::args_os().skip(1);
        let bad = || io::Error::other(usage());
        let (mut jobs, mut logs, mut preview, mut lib) = (None, None, None, None);
        let mut no_core = false;
        while let Some(key) = cli.next() {
            let key = key.into_string().map_err(|_| bad())?;
            if key == "--help" || key == "-h" {
                println!("{}", usage());
                std::process::exit(0)
            }
            if key == "--no-jcore" {
                if no_core || lib.is_some() {
                    return Err(bad());
                }
                no_core = true;
                continue;
            }
            let value = cli
                .next()
                .and_then(|s| s.into_string().ok())
                .ok_or_else(bad)?;
            match key.as_str() {
                "--jobs" if jobs.is_none() => {
                    jobs = Some(
                        value
                            .parse()
                            .ok()
                            .filter(|n| (1..=100).contains(n))
                            .ok_or_else(bad)?,
                    )
                }
                "--logs" if logs.is_none() && Path::new(&value).is_absolute() => logs = Some(value),
                "--preview" if preview.is_none() => {
                    preview = Some(value.parse().map_err(|_| bad())?)
                }
                "--jcore" if !no_core && lib.is_none() => lib = Some(value),
                _ => return Err(bad()),
            }
        }
        if preview.is_some() && logs.is_none() {
            return Err(bad());
        }
        let core = if no_core {
            None
        } else {
            Core::discover(lib.as_deref().map(Path::new))?
        };
        let capacity = jobs.unwrap_or_else(|| {
            std::thread::available_parallelism().map_or(1, |n| n.get().div_ceil(2).min(32))
        });
        // Reserve descriptors for protocol, kqueue, launch and bookkeeping.
        let mut limit = libc::rlimit {
            rlim_cur: 0,
            rlim_max: 0,
        };
        // SAFETY: getrlimit writes a single structure to a live pointer.
        if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let per_job = if logs.is_some() { 4 } else { 2 };
        let capacity = capacity.min((limit.rlim_cur as usize).saturating_sub(16) / per_job);
        if capacity == 0 {
            return Err(io::Error::other("not enough file descriptors for a job"));
        }
        let logs = logs
            .map(|path| {
                tempfile::Builder::new()
                    .prefix("jterm-")
                    .permissions(Permissions::from_mode(0o700))
                    .tempdir_in(path)
                    .map(|d| d.keep())
            })
            .transpose()?;
        Ok(Self {
            capacity,
            logs,
            preview: preview.unwrap_or(u64::MAX),
            core,
        })
    }
}

// Serialize borrowed results directly. A grouped reply needs only its own ID and row.
#[derive(Serialize)]
#[serde(tag = "event", rename = "done")]
struct ReadDone<T> {
    id: u32,
    ok: bool,
    reply: T,
}

#[derive(Serialize)]
struct ReadRow<'a> {
    id: u32,
    results: &'a [Value],
}

struct Runner {
    config: Config,
    queue: Queue,
    waiting: VecDeque<Task>,
    running: HashMap<u32, Job>,
    // Never reuse IDs, including after completion or cancellation.
    outcomes: HashMap<u32, Option<bool>>,
}

impl Runner {
    fn request(&mut self, frame: &[u8]) -> io::Result<()> {
        // Serde's internally tagged enum also accepts positional arrays.
        // Only an explicit JSON object may authorize a run or cancellation.
        if frame.trim_ascii_start().first() != Some(&b'{') {
            return reject(None, "expected a JSON object");
        }
        let request = match serde_json::from_slice(frame) {
            Ok(v) => v,
            Err(err) => return reject(None, err),
        };
        let task = match request {
            Request::Cancel { id } => {
                if let Some(job) = self.running.get_mut(&id) {
                    if let Err(e) = job.cancel() {
                        return reject(Some(id), e);
                    }
                    return Ok(());
                }
                if let Some(i) = self.waiting.iter().position(|t| t.id == id) {
                    self.waiting.remove(i);
                    return self.stop(id, "canceled before start");
                }
                return reject(Some(id), "no pending or running job");
            }
            Request::Run { id, argv, after } => {
                if argv.is_empty()
                    || argv.len() > 1024
                    || !Path::new(&argv[0]).is_absolute()
                    || argv.iter().any(|a| a.contains('\0'))
                {
                    return reject(
                        Some(id),
                        "expected an absolute executable and up to 1024 UTF-8 argv words without NUL",
                    );
                }
                Task {
                    id,
                    after,
                    work: Work::Run(argv),
                }
            }
            Request::Read { id, reads, after } => {
                if self.config.core.is_none() {
                    return reject(Some(id), "JCore disabled");
                }
                Task {
                    id,
                    after,
                    work: Work::Read(reads),
                }
            }
        };
        let id = task.id;
        if id == 0 || self.outcomes.contains_key(&id) {
            return reject(Some(id), "expected a new positive id");
        }
        if self.outcomes.len() == 65536 || self.waiting.len() >= 1024 {
            return reject(Some(id), "job limit exceeded");
        }
        if task.after.len() > 100 || task.after.iter().any(|d| !self.outcomes.contains_key(d)) {
            return reject(
                Some(id),
                "after expects at most 100 previously accepted IDs",
            );
        }
        self.outcomes.insert(id, None);
        self.waiting.push_back(task);
        emit(json!({"event":"queued","id":id}))
    }

    fn stop(&mut self, id: u32, error: impl ToString) -> io::Result<()> {
        self.outcomes.insert(id, Some(false));
        emit(json!({"event":"done","id":id,"ok":false,"status":null,"error":error.to_string()}))
    }

    fn read_done(&mut self, id: u32, results: &[Value], reply: impl Serialize) -> io::Result<()> {
        let ok = !results.is_empty() && results.iter().all(|row| row["status"] == 0);
        self.outcomes.insert(id, Some(ok));
        emit(ReadDone { id, ok, reply })
    }

    // Work is already queued. Never pull a read across a program or dependency.
    fn batch_reads(&mut self, at: usize) -> io::Result<bool> {
        let mut commands = Vec::new();
        for task in self.waiting.range(at..).take(4) {
            let Work::Read(reads) = &task.work else { break };
            let Some([cmd]) = reads.as_array().map(Vec::as_slice) else {
                break;
            };
            if !task.after.is_empty()
                || !matches!(
                    cmd[0].as_str(),
                    Some("head" | "tail" | "cat" | "wc" | "grep" | "sed")
                )
                || !cmd.as_array().is_some_and(|a| {
                    (2..=5).contains(&a.len())
                        && a.iter()
                            .all(|s| s.as_str().is_some_and(|s| !s.contains('\0')))
                })
            {
                break;
            }
            commands.push(cmd);
        }
        if commands.len() < 2 {
            return Ok(false);
        }
        let request = json!({"id":0,"reads":commands});
        if serde_json::to_vec(&request)?.len() > 65536 {
            return Ok(false);
        }
        let Ok(reply) = self.config.core.as_mut().unwrap().read(&request) else {
            return Ok(false);
        };
        let Some(rows) = reply["results"]
            .as_array()
            .filter(|r| r.len() == commands.len())
        else {
            return Ok(false);
        };
        for row in rows {
            let id = self.waiting.remove(at).unwrap().id;
            let results = std::slice::from_ref(row);
            self.read_done(id, results, ReadRow { id, results })?;
        }
        Ok(true)
    }

    fn dispatch(&mut self) -> io::Result<()> {
        let mut i = 0;
        while let Some(task) = self.waiting.get(i) {
            if self.running.len() >= self.config.capacity {
                break;
            }
            if task.after.iter().any(|d| self.outcomes[d] == Some(false)) {
                let id = self.waiting.remove(i).unwrap().id;
                self.stop(id, "dependency failed")?;
            } else if task.after.iter().any(|d| self.outcomes[d].is_none()) {
                i += 1;
            } else {
                // Start independent programs while the first synchronous read loads JCore.
                // Reserve its slot and never cross a dependency or reorder programs.
                let mut next = i;
                if let Some(core @ Core::Pending(..)) = self.config.core.as_mut()
                    && self.running.len() + 1 < self.config.capacity
                {
                    let mut independent = self
                        .waiting
                        .range(i + 1..)
                        .take_while(|t| t.after.is_empty());
                    if matches!(task.work, Work::Read(_)) {
                        if let Some(offset) =
                            independent.position(|t| matches!(t.work, Work::Run(_)))
                        {
                            core.lookup();
                            next += offset + 1;
                        }
                    } else if self.running.is_empty()
                        && independent
                            .take(self.config.capacity - 1)
                            .any(|t| matches!(t.work, Work::Read(_)))
                    {
                        core.lookup();
                    }
                }
                if matches!(self.waiting[next].work, Work::Read(_))
                    && self.waiting.len() > next + 1
                    && self.batch_reads(next)?
                {
                    continue;
                }
                let Task { id, work, .. } = self.waiting.remove(next).unwrap();
                match work {
                    Work::Read(reads) => {
                        match self
                            .config
                            .core
                            .as_mut()
                            .unwrap()
                            .read(&json!({"id":id,"reads":reads}))
                        {
                            Ok(reply) => {
                                let results = reply["results"]
                                    .as_array()
                                    .map(Vec::as_slice)
                                    .unwrap_or_default();
                                self.read_done(id, results, &reply)?;
                            }
                            Err(e) => self.stop(id, e)?,
                        }
                    }
                    Work::Run(argv) => match Job::launch(
                        self.config.logs.as_deref(),
                        false,
                        &self.queue,
                        id,
                        &argv,
                    ) {
                        Ok(job) => {
                            self.running.insert(id, job);
                            emit(json!({"event":"started","id":id}))?;
                        }
                        Err(e) => self.stop(id, e)?,
                    },
                }
            }
        }
        Ok(())
    }

    fn reap(&mut self) -> io::Result<()> {
        for (&id, job) in &mut self.running {
            if job.pipes.iter().any(Option::is_some) {
                continue;
            }
            if let Some(exit) = job.child.try_wait()? {
                job.reaped = true;
                let ok = exit.success() && !job.canceled;
                self.outcomes.insert(id, Some(ok));
                emit(
                    json!({"event":"done","id":id,"ok":ok,"status":exit.code(),"signal":exit.signal(),
                    "canceled":job.canceled,"stdout_bytes":job.bytes[0],"stderr_bytes":job.bytes[1],
                    "truncated":job.bytes.iter().any(|n| *n>self.config.preview),
                    "elapsed_us":job.start.elapsed().as_micros()}),
                )?;
            }
        }
        self.running.retain(|_, j| !j.reaped);
        Ok(())
    }

    fn run(&mut self) -> io::Result<()> {
        emit(
            json!({"event":"ready","jobs":self.config.capacity,"logs":self.config.logs,"jcore":self.config.core.is_some()}),
        )?;
        let mut input = [0; 16384];
        let mut line = Vec::new();
        let mut frame = Vec::new();
        let mut eof = false;
        let mut oversized = false;
        while !eof || !self.running.is_empty() || !self.waiting.is_empty() {
            match self.queue.wait()? {
                Event::Shutdown => return Err(io::Error::other("interrupted")),
                Event::Input => {
                    // SAFETY: fd 0 is only consumed here. No line reader can
                    // block cancellation or a child on a partial request.
                    let n = unsafe { libc::read(0, input.as_mut_ptr().cast(), input.len()) };
                    if n < 0 {
                        return Err(io::Error::last_os_error());
                    }
                    if n == 0 {
                        eof = true;
                        self.queue.stop_input()?;
                        if !line.is_empty() || oversized {
                            reject(None, "incomplete request")?;
                        }
                    }
                    for part in input[..n as usize].split_inclusive(|b| *b == b'\n') {
                        if line.len() + part.len() > FRAME {
                            oversized = true;
                        }
                        if !oversized {
                            line.extend_from_slice(part);
                        }
                        if part.ends_with(b"\n") {
                            if oversized {
                                reject(None, "request exceeds 64 KiB")?;
                            } else {
                                self.request(&line)?;
                            }
                            line.clear();
                            oversized = false;
                        }
                    }
                }
                Event::Data(id, stream) => {
                    let job = self.running.get_mut(&id).unwrap();
                    // Protocol input has been consumed or copied to line.
                    // Share its scratch space across every active child.
                    job.drain(id, stream, self.config.preview, &mut input, &mut frame)?;
                    // No slot or dependency can become available mid-stream.
                    // A separate SIGCHLD event wakes jobs already at EOF.
                    if job.pipes.iter().any(Option::is_some) {
                        continue;
                    }
                }
                Event::Child => {
                    // A fork in progress when killpg ran can finish before the
                    // parent exits. Sweep again while its PID is still reserved.
                    for job in self.running.values_mut().filter(|j| j.canceled) {
                        // Darwin can also return EPERM for a group with only
                        // zombies. The initial kill succeeded. Reap normally.
                        let _ = job.cancel();
                    }
                }
                Event::Writable => continue,
            }
            self.reap()?;
            self.dispatch()?;
        }
        Ok(())
    }
}

fn serve() -> io::Result<()> {
    Runner {
        config: Config::parse()?,
        queue: Queue::new(true)?,
        waiting: VecDeque::new(),
        running: HashMap::new(),
        outcomes: HashMap::new(),
    }
    .run()
}

fn main() -> ExitCode {
    let mut words: Vec<_> = env::args_os().skip(1).collect();
    if let [flag, _, mode, ..] = words.as_slice()
        && flag == "--jobs"
        && (mode == "run" || mode == "sh")
    {
        words[..3].rotate_right(1);
    }
    let mut args = words.into_iter();
    let result = match args.next().as_deref().and_then(|a| a.to_str()) {
        Some(mode @ ("run" | "sh")) => args
            .map(|a| a.into_string())
            .collect::<Result<_, _>>()
            .map_err(|_| io::Error::other("arguments must be UTF-8"))
            .and_then(|words| run::main(mode == "sh", words)),
        _ => serve().map(|()| 0),
    };
    match result {
        Ok(code) => ExitCode::from(code),
        Err(e) => {
            let _ = writeln!(io::stderr(), "jterm-jobs: {e}");
            ExitCode::from(2)
        }
    }
}
