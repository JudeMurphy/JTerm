//! Several commands in one call, plain text back in the order they were given.
use crate::queue::{Event, Queue};
use crate::{Job, write_all};
use std::{
    collections::HashMap,
    fs::File,
    io::{self, Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    os::unix::process::ExitStatusExt,
    path::PathBuf,
    time::Instant,
};

pub const USAGE: &str =
    "       jterm-jobs run [--jobs N] [--limit BYTES] [--tail LINES] COMMAND [ARG ...] ::: COMMAND [ARG ...] ...
       jterm-jobs sh [--jobs N] [--limit BYTES] [--tail LINES] 'SHELL LINE' 'SHELL LINE' ...";
// Agent hosts commonly cut a reply at 30,000 characters.
const LIMIT: usize = 24_000;

struct Plan {
    jobs: Vec<Vec<String>>,
    width: usize,
    limit: usize,
    tail: Option<usize>,
}

/// Free cores. A busy Mac still gets a few at once, since jobs often only wait.
fn width(cores: usize, busy: usize) -> usize {
    cores
        .saturating_sub(busy)
        .clamp((cores / 4).clamp(4, 32), 32)
}

fn default_width() -> usize {
    let cores = std::thread::available_parallelism().map_or(2, |n| n.get());
    let mut load = [0.0];
    // SAFETY: getloadavg writes at most one value.
    let busy = if unsafe { libc::getloadavg(load.as_mut_ptr(), 1) } == 1 {
        load[0] as usize
    } else {
        0
    };
    width(cores, busy)
}

fn plan(shell: bool, args: Vec<String>) -> Option<Plan> {
    let mut args = args.into_iter().peekable();
    let (mut jobs, mut limit, mut tail) = (None, LIMIT, None);
    while let Some(key) = args.next_if(|a| a.starts_with("--")) {
        let value = args.next()?.parse().ok()?;
        match key.as_str() {
            "--jobs" if jobs.is_none() && (1..=100).contains(&value) => jobs = Some(value),
            "--limit" => limit = value,
            "--tail" => tail = Some(value),
            _ => return None,
        }
    }
    let words: Vec<String> = args.collect();
    let list: Vec<Vec<String>> = if shell {
        let own = std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/bin/jbash"));
        let path = own.filter(|p| p.is_file()).unwrap_or("/bin/bash".into());
        let path = path.to_str()?.to_owned();
        words
            .into_iter()
            .map(|line| vec![path.clone(), "-c".into(), line])
            .collect()
    } else {
        words
            .split(|w| w == ":::")
            .map(<[String]>::to_vec)
            .collect()
    };
    if list.is_empty() || list.len() > 1000 || list.iter().any(|j| j.is_empty() || j[0].is_empty())
    {
        return None;
    }
    Some(Plan {
        width: jobs.unwrap_or_else(default_width).min(list.len()),
        limit,
        tail,
        jobs: list,
    })
}

/// Keeps the start and the end. The whole output goes to a private file once it is too long.
#[derive(Default)]
struct Capture {
    head: Vec<u8>,
    tail: Vec<u8>,
    total: usize,
    file: Option<Result<(File, PathBuf), String>>,
}

impl Capture {
    fn add(&mut self, bytes: &[u8], limit: usize, id: u32, dir: &mut Option<PathBuf>) {
        self.total += bytes.len();
        let start = limit / 4;
        let keep = limit - start;
        let mut suffix = if self.file.is_none() {
            self.head.extend_from_slice(bytes);
            if limit == 0 || self.total <= limit {
                return;
            }
            self.file = Some(save(id, &self.head, dir).map_err(|e| e.to_string()));
            &self.head[start..]
        } else {
            if let Some(Ok((file, _))) = &mut self.file
                && let Err(e) = file.write_all(bytes)
            {
                self.file = Some(Err(e.to_string()));
            }
            bytes
        };
        // Preserve the extra lines available to last() until the usual trim threshold.
        let len = self.tail.len() + suffix.len();
        if len > 2 * keep {
            let drop = len - keep;
            suffix = &suffix[drop.saturating_sub(self.tail.len())..];
            self.tail.drain(..drop.min(self.tail.len()));
        }
        self.tail.extend_from_slice(suffix);
        self.head.truncate(start);
    }

    /// Only the last lines. None when nothing would be cut, the lines are not at hand or
    /// exceed the limit, or the rest cannot be saved. The usual report shows more then.
    fn last(
        &mut self,
        count: usize,
        limit: usize,
        id: u32,
        dir: &mut Option<PathBuf>,
    ) -> Option<Vec<u8>> {
        let kept = if self.file.is_some() {
            &self.tail
        } else {
            &self.head
        };
        let body = kept.strip_suffix(b"\n").unwrap_or(kept);
        let start = if count == 0 {
            kept.len()
        } else if count <= 64 {
            // Long records pay for vector searches. For large line counts
            // keep one scalar pass over potentially dense output.
            memchr::memrchr_iter(b'\n', body).nth(count - 1)? + 1
        } else {
            let mut ends = body.iter().enumerate().rev().filter(|(_, b)| **b == b'\n');
            ends.nth(count - 1)?.0 + 1
        };
        if start == 0 || (limit != 0 && kept.len() - start > limit) {
            return None;
        }
        let shown = &kept[start..];
        match &self.file {
            Some(Err(_)) => return None,
            Some(Ok(_)) => {}
            None => self.file = Some(Ok(save(id, &self.head, dir).ok()?)),
        }
        let mut out = self.note(self.total - shown.len());
        out.extend_from_slice(shown);
        Some(out)
    }

    fn note(&self, gone: usize) -> Vec<u8> {
        let place = match self.file.as_ref() {
            Some(Ok((_, path))) => format!("all in {}", path.display()),
            Some(Err(e)) => format!("not saved: {e}"),
            None => unreachable!("only cut output has a note"),
        };
        format!("[... {gone} bytes cut, {place} ...]\n").into_bytes()
    }

    fn text(mut self, limit: usize) -> Vec<u8> {
        if self.file.is_none() {
            return self.head;
        }
        self.tail
            .drain(..self.tail.len().saturating_sub(limit - limit / 4));
        // Cut at line ends where there are any.
        if let Some(i) = memchr::memrchr(b'\n', &self.head) {
            self.head.truncate(i + 1);
        }
        if let Some(i) = memchr::memchr(b'\n', &self.tail[..self.tail.len().saturating_sub(1)]) {
            self.tail.drain(..=i);
        }
        let gone = self.total - self.head.len() - self.tail.len();
        if !self.head.ends_with(b"\n") {
            self.head.push(b'\n');
        }
        let note = self.note(gone);
        self.head.extend(note);
        self.head.append(&mut self.tail);
        self.head
    }
}

fn save(id: u32, start: &[u8], dir: &mut Option<PathBuf>) -> io::Result<(File, PathBuf)> {
    if dir.is_none() {
        *dir = Some(
            tempfile::Builder::new()
                .prefix("jterm-")
                .permissions(std::fs::Permissions::from_mode(0o700))
                .tempdir()?
                .keep(),
        );
    }
    let path = dir.as_ref().unwrap().join(format!("{id}.log"));
    let mut file = File::options()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)?;
    file.write_all(start)?;
    Ok((file, path))
}

struct Finished {
    code: i32,
    note: String,
    seconds: f64,
    text: Vec<u8>,
}

pub fn main(shell: bool, args: Vec<String>) -> io::Result<u8> {
    let Some(Plan {
        jobs,
        width,
        limit,
        tail,
    }) = plan(shell, args)
    else {
        return Err(io::Error::other(crate::usage()));
    };
    let limit = if limit == 0 {
        0
    } else {
        (limit / jobs.len()).max(1000)
    };
    let start = Instant::now();
    let queue = Queue::new(false)?;
    let mut running: HashMap<u32, (Job, Capture)> = HashMap::new();
    let mut finished: HashMap<usize, Finished> = HashMap::new();
    let (mut next, mut shown, mut dir) = (0, 0, None);
    let (mut first, mut failed) = (0, Vec::new());
    let mut chunk = vec![0; 65536];
    while shown < jobs.len() {
        while next < jobs.len() && running.len() < width {
            match Job::launch(None, true, &queue, next as u32 + 1, &jobs[next]) {
                Ok(job) => {
                    running.insert(next as u32 + 1, (job, Capture::default()));
                }
                Err(e) => {
                    let code = if e.kind() == io::ErrorKind::NotFound {
                        127
                    } else {
                        126
                    };
                    let text = format!("{}: {e}\n", jobs[next][0]).into_bytes();
                    finished.insert(
                        next,
                        Finished {
                            code,
                            note: "not started".into(),
                            seconds: 0.0,
                            text,
                        },
                    );
                }
            }
            next += 1;
        }
        while let Some(done) = finished.remove(&shown) {
            let words = &jobs[shown];
            let line = if shell {
                words[2].clone()
            } else {
                words.join(" ")
            };
            shown += 1;
            if done.code != 0 {
                failed.push(format!("{shown} ({})", done.note));
                if first == 0 {
                    first = done.code;
                }
            }
            let mut name: String = line
                .trim()
                .replace(['\n', '\r'], " ")
                .chars()
                .take(120)
                .collect();
            if name.len() < line.trim().len() {
                name.push_str(" ...");
            }
            let mut out = format!(
                "== {shown}/{} {}, {:.1} s: {name}\n",
                jobs.len(),
                done.note,
                done.seconds
            )
            .into_bytes();
            // Keep short reports in one write, but never copy a large body into the header.
            if done.text.len() >= chunk.len() {
                write_all(&out)?;
                write_all(&done.text)?;
                if !done.text.ends_with(b"\n") {
                    write_all(b"\n")?;
                }
                continue;
            }
            out.extend(done.text);
            if !out.ends_with(b"\n") {
                out.push(b'\n');
            }
            write_all(&out)?;
        }
        if running.is_empty() {
            continue;
        }
        match queue.wait()? {
            Event::Shutdown => return Err(io::Error::other("interrupted")),
            Event::Data(id, _) => {
                let (job, text) = running.get_mut(&id).unwrap();
                let n = job.pipes[0].as_mut().unwrap().read(&mut chunk)?;
                if n == 0 {
                    job.pipes[0] = None;
                } else {
                    text.add(&chunk[..n], limit, id, &mut dir);
                    continue;
                }
            }
            Event::Child => {}
            Event::Input | Event::Writable => continue,
        }
        let mut ended = Vec::new();
        for (&id, (job, _)) in &mut running {
            if job.pipes[0].is_none()
                && let Some(exit) = job.child.try_wait()?
            {
                job.reaped = true;
                ended.push((id, exit));
            }
        }
        for (id, exit) in ended {
            let (job, mut text) = running.remove(&id).unwrap();
            let (code, note) = match exit.signal() {
                Some(s) => (128 + s, format!("signal {s}")),
                None => (
                    exit.code().unwrap_or(1),
                    format!("exit {}", exit.code().unwrap_or(1)),
                ),
            };
            let seconds = job.start.elapsed().as_secs_f64();
            // A failed job keeps its usual report, the reason is rarely in the last lines.
            let last = tail
                .filter(|_| code == 0)
                .and_then(|n| text.last(n, limit, id, &mut dir));
            finished.insert(
                id as usize - 1,
                Finished {
                    code,
                    note,
                    seconds,
                    text: last.unwrap_or_else(|| text.text(limit)),
                },
            );
        }
    }
    let result = if failed.is_empty() {
        "all ok".into()
    } else {
        format!("FAILED {}", failed.join(", "))
    };
    write_all(
        format!(
            "== {} jobs, {width} at once, {:.1} s, {result}\n",
            jobs.len(),
            start.elapsed().as_secs_f64()
        )
        .as_bytes(),
    )?;
    Ok(first as u8)
}

#[cfg(test)]
mod tests {
    use super::width;

    #[test]
    fn a_busy_mac_still_runs_several_jobs() {
        // cores, load, jobs at once
        for (cores, busy, want) in [
            (32, 0, 32),
            (32, 20, 12),
            (32, 90, 8),
            (8, 0, 8),
            (8, 30, 4),
            (2, 9, 4),
            (64, 0, 32),
            (192, 500, 32),
        ] {
            assert_eq!(width(cores, busy), want, "{cores} cores, load {busy}");
        }
    }
}

#[test]
fn large_reads_keep_the_exact_suffix_without_growing_for_the_whole_read() {
    let mut capture = Capture {
        file: Some(Err(String::new())),
        ..Capture::default()
    };
    let mut old = Vec::new();
    let mut root = None;
    for len in [750, 750, 1, 749, 751, 65536, 1500, 1501, 11] {
        let bytes: Vec<u8> = (0..len).map(|n| n as u8).collect();
        old.extend_from_slice(&bytes);
        if old.len() > 1500 {
            old.drain(..old.len() - 750);
        }
        capture.add(&bytes, 1000, 1, &mut root);
        assert_eq!(capture.tail, old);
        assert!(capture.tail.capacity() < 65536);
    }
}

#[test]
fn long_tail_keeps_binary_records_and_the_final_newline() {
    let dir = tempfile::tempdir().unwrap();
    for count in [1, 64, 65] {
        for end in [b"".as_slice(), b"\n"] {
            let mut capture = Capture::default();
            let mut root = Some(dir.path().to_owned());
            let mut data = b"first\n".to_vec();
            let mut records = b"x\n".repeat(count - 1);
            records.extend([0xff; 65537]);
            records.extend(end);
            data.extend(&records);
            capture.add(&data, 0, 1, &mut root);
            let id = (count * 2 + end.len()) as u32;
            let output = capture.last(count, 0, id, &mut root).unwrap();
            assert_eq!(output.splitn(2, |b| *b == b'\n').nth(1).unwrap(), records);
            assert_eq!(
                std::fs::read(dir.path().join(format!("{id}.log"))).unwrap(),
                data
            );
        }
    }
}
