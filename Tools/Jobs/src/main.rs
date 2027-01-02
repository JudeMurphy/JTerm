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

const BATCH: usize = 4;
const FRAME: usize = 64 * 1024;
const CHUNK: usize = 16 * 1024;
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

fn binary(input: &[u8], dest: &mut [u8]) {
    #[cfg(target_arch = "aarch64")]
    let (input, dest) = {
        use std::arch::aarch64::*;
        const TABLE: &[u8; 64] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let (blocks, tail) = input.as_chunks::<48>();
        let (encoded, rest) = dest.split_at_mut(blocks.len() * 64);
        // SAFETY: NEON is standard on Apple Silicon. Each 48-byte input block
        // yields 16 triples and exactly 64 bytes in the matching output block.
        unsafe {
            let table = vld1q_u8_x4(TABLE.as_ptr());
            let mask = vdupq_n_u8(63);
            for (src, dst) in blocks.iter().zip(encoded.chunks_exact_mut(64)) {
                let uint8x16x3_t(a, b, c) = vld3q_u8(src.as_ptr());
                let indices = uint8x16x4_t(
                    vqtbl4q_u8(table, vshrq_n_u8::<2>(a)),
                    vqtbl4q_u8(
                        table,
                        vandq_u8(vsliq_n_u8::<4>(vshrq_n_u8::<4>(b), a), mask),
                    ),
                    vqtbl4q_u8(
                        table,
                        vandq_u8(vsliq_n_u8::<2>(vshrq_n_u8::<6>(c), b), mask),
                    ),
                    vqtbl4q_u8(table, vandq_u8(c, mask)),
                );
                vst4q_u8(dst.as_mut_ptr(), indices);
            }
        }
        (tail, rest)
    };
    STANDARD.encode_slice(input, dest).unwrap();
}

#[test]
fn binary_matches_standard_at_all_block_boundaries() {
    let input: Vec<_> = (0..=CHUNK).map(|i| (i * 73 + i / 11) as u8).collect();
    for n in (0..512).chain(CHUNK - 48..=CHUNK) {
        let part = &input[1..=n];
        let mut dest = vec![0; n.div_ceil(3) * 4];
        binary(part, &mut dest);
        assert_eq!(dest, STANDARD.encode(part).as_bytes());
    }
}

// Only the payload is variable text. Stream names are fixed protocol constants.
fn output(frame: &mut Vec<u8>, id: u32, offset: u64, stream: usize, part: &[u8]) -> io::Result<()> {
    frame.clear();
    let text = simdutf8::compat::from_utf8(part).ok();
    if text.is_none() {
        frame.extend_from_slice(br#"{"base64":""#);
        let start = frame.len();
        frame.resize(start + part.len().div_ceil(3) * 4, 0);
        // Standard base64 contains no JSON escapes.
        binary(part, &mut frame[start..]);
        frame.extend_from_slice(br#"","#);
    } else {
        frame.push(b'{');
    }
    write!(
        frame,
        r#""event":"output","id":{id},"offset":{offset},"stream":"{}""#,
        STREAMS[stream]
    )?;
    if let Some(text) = text {
        frame.extend_from_slice(br#","text":"#);
        quoted(frame, text)?;
    }
    frame.push(b'}');
    Ok(())
}

#[cfg(target_arch = "aarch64")]
#[inline]
fn escape_mask(block: &[u8]) -> u64 {
    use std::arch::aarch64::*;
    assert!(block.len() >= 16);
    // SAFETY: Each block has 16 bytes. NEON is standard on Apple Silicon.
    let mask = unsafe {
        let v = vld1q_u8(block.as_ptr());
        let special = vorrq_u8(
            vceqq_u8(v, vdupq_n_u8(b'"')),
            vceqq_u8(v, vdupq_n_u8(b'\\')),
        );
        let hits = vorrq_u8(special, vcltq_u8(v, vdupq_n_u8(32)));
        // Narrow each pair of bytes to a pair of nibbles.
        vget_lane_u64::<0>(vreinterpret_u64_u8(vshrn_n_u16::<4>(vreinterpretq_u16_u8(
            hits,
        ))))
    };
    mask & 0x1111_1111_1111_1111
}

#[cfg(target_arch = "aarch64")]
fn dense_prefix(frame: &mut Vec<u8>, bytes: &[u8]) -> usize {
    use std::arch::aarch64::*;
    // Each bit selects the backslash before the corresponding byte.
    static SHUFFLE: [[u8; 16]; 256] = {
        let mut table = [[0; 16]; 256];
        let mut mask = 0;
        while mask < 256 {
            let mut n = 0;
            let mut i = 0;
            while i < 8 {
                if mask >> i & 1 != 0 {
                    table[mask][n] = 2 * i;
                    n += 1;
                }
                table[mask][n] = 2 * i + 1;
                n += 1;
                i += 1;
            }
            mask += 1;
        }
        table
    };
    let mut used = 0;
    // Each half block emits 8..16 bytes. A full-width store always fits
    // in the worst-case space for the remaining input.
    // Allow for wider IDs and offsets on later frames in the same buffer.
    frame.reserve((bytes.len() * 2).saturating_add(128usize.saturating_sub(frame.len())));
    let mut end = frame.len();
    // SAFETY: NEON is standard on Apple Silicon. Each load has 16 valid
    // bytes and both shuffle indices are eight-bit masks. The stores
    // initialize every byte through end before updating the Vec length.
    unsafe {
        let weights = vld1q_u8([1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128].as_ptr());
        let codes = vld1q_u8(b"\0\0\0\0\0\0\0\0btn\0fr\0\0".as_ptr());
        let slash = vdupq_n_u8(b'\\');
        for block in bytes.chunks_exact(16) {
            let v = vld1q_u8(block.as_ptr());
            let control = vcltq_u8(v, vdupq_n_u8(32));
            let mapped = vbslq_u8(control, vqtbl1q_u8(codes, v), v);
            // Leave six-byte escapes to the general path.
            if vminvq_u8(mapped) == 0 {
                break;
            }
            let special = vorrq_u8(
                control,
                vorrq_u8(vceqq_u8(v, slash), vceqq_u8(v, vdupq_n_u8(b'"'))),
            );
            let bits = vandq_u8(special, weights);
            for (mask, pairs) in [
                (vaddv_u8(vget_low_u8(bits)), vzip1q_u8(slash, mapped)),
                (vaddv_u8(vget_high_u8(bits)), vzip2q_u8(slash, mapped)),
            ] {
                let indices = vld1q_u8(SHUFFLE[mask as usize].as_ptr());
                vst1q_u8(frame.as_mut_ptr().add(end), vqtbl1q_u8(pairs, indices));
                end += 8 + mask.count_ones() as usize;
            }
            used += 16;
        }
        frame.set_len(end);
    }
    used
}

#[test]
fn dense_json_matches_serde() {
    let mut frame = Vec::new();
    // Split a UTF-8 character between the vector prefix and the fallback.
    let text = "\"".repeat(79) + "東\x01京都\n";
    quoted(&mut frame, &text).unwrap();
    assert_eq!(frame, serde_json::to_vec(&text).unwrap());
    for mask in 0..256 {
        let mut bytes = vec![b'"'; 64];
        for i in 0..32 {
            bytes.push(if mask & (1 << (i % 8)) == 0 {
                b'x'
            } else {
                b"\x08\t\n\x0c\r\\\""[i % 7]
            });
        }
        bytes.extend(0..32);
        for end in 80..=bytes.len() {
            let text = std::str::from_utf8(&bytes[..end]).unwrap();
            frame.clear();
            quoted(&mut frame, text).unwrap();
            assert_eq!(frame, serde_json::to_vec(text).unwrap());
        }
    }
}

#[cfg(target_arch = "aarch64")]
#[inline(never)]
fn dense_lines(bytes: &[u8]) -> bool {
    // ANSI escapes require six output bytes. The vector encoder stops at them.
    // A lone escape at the start of a long line is a poor predictor.
    // Three escapes per 128 bytes pay for the vector expansion.
    let mut count = 0;
    for block in bytes[..bytes.len().min(128)].chunks_exact(16) {
        let mask = escape_mask(block);
        if mask != 0 && block[mask.trailing_zeros() as usize / 4] == 0x1b {
            return false;
        }
        count += mask.count_ones();
    }
    count >= 3
}

fn quoted(frame: &mut Vec<u8>, text: &str) -> io::Result<()> {
    #[cfg(target_arch = "aarch64")]
    if text.len() >= 64 {
        // One fixed-width copy per escape. Only the first 2 or 6 bytes
        // belong to the output. Byte 7 records that length.
        static ESCAPES: [[u8; 8]; 128] = {
            let hex = b"0123456789abcdef";
            let mut table = [[0; 8]; 128];
            let mut i = 0;
            while i < table.len() {
                let byte = i as u8;
                let short = match byte {
                    b'"' | b'\\' => byte,
                    b'\n' => b'n',
                    b'\t' => b't',
                    b'\r' => b'r',
                    8 => b'b',
                    12 => b'f',
                    _ => 0,
                };
                table[i] = if short == 0 {
                    [b'\\', b'u', b'0', b'0', hex[i >> 4], hex[i & 15], 0, 6]
                } else {
                    [b'\\', short, 0, 0, 0, 0, 0, 2]
                };
                i += 1;
            }
            table
        };
        frame.push(b'"');
        let bytes = text.as_bytes();
        let mut start = if dense_lines(bytes) {
            dense_prefix(frame, bytes)
        } else {
            0
        };
        for i in (start..bytes.len()).step_by(16) {
            // Overlap the final block and ignore escapes already emitted.
            let base = i.min(bytes.len() - 16);
            let mut mask = escape_mask(&bytes[base..]);
            while mask != 0 {
                let at = base + mask.trailing_zeros() as usize / 4;
                mask &= mask - 1;
                if at < start {
                    continue;
                }
                if at != start {
                    // A fixed-width copy avoids a memmove call for each short run
                    // in JSON and colored output. The unused suffix is never emitted.
                    if at - start < 16 && start <= bytes.len() - 16 {
                        let end = frame.len() + (at - start);
                        frame.extend_from_slice(&bytes[start..start + 16]);
                        frame.truncate(end);
                    } else {
                        frame.extend_from_slice(&bytes[start..at]);
                    }
                }
                let escape = &ESCAPES[bytes[at] as usize];
                let end = frame.len() + escape[7] as usize;
                frame.extend_from_slice(escape);
                frame.truncate(end);
                start = at + 1;
            }
        }
        frame.extend_from_slice(&bytes[start..]);
        frame.push(b'"');
        return Ok(());
    }
    Ok(serde_json::to_writer(frame, text)?)
}

#[test]
fn quoted_lines_match_serde_across_probe_boundaries() {
    let mut frame = Vec::new();
    for width in [15, 16, 17, 30, 42, 43, 63, 64, 65, 127, 128, 129] {
        for tail in ["\n", "\t", "\\", "\"", "\x1b[0m", "\0", "東京\r\n"] {
            let text = ("x".repeat(width) + tail).repeat(8);
            for start in 0..16 {
                let slice = &text[start..];
                frame.clear();
                quoted(&mut frame, slice).unwrap();
                assert_eq!(frame, serde_json::to_vec(slice).unwrap());
            }
        }
    }
}

#[test]
fn consecutive_escapes_keep_exact_lengths_in_reused_frames() {
    let mut frame = Vec::new();
    for byte in (0..32).chain([b'"', b'\\']) {
        for width in [63, 64, 65, CHUNK - 1, CHUNK] {
            let mut text = "x".repeat(width - 3);
            text.push('\0');
            text.push(byte as char);
            text.push(byte as char);
            let start = frame.len();
            quoted(&mut frame, &text).unwrap();
            assert_eq!(&frame[start..], serde_json::to_vec(&text).unwrap());
        }
    }
}

#[test]
fn output_matches_json_for_every_tail_and_escape() {
    let mut frame = Vec::new();
    let mut data = vec![b'x'; 48];
    for byte in (0..=127).chain("東京🧱".bytes()).chain([0xff]) {
        data.push(byte);
        for pad in 0..16 {
            let part = &data[pad..];
            output(&mut frame, u32::MAX, u64::MAX, 1, part).unwrap();
            let mut expected =
                json!({"event":"output","id":u32::MAX,"offset":u64::MAX,"stream":"stderr"});
            if let Ok(text) = std::str::from_utf8(part) {
                expected["text"] = json!(text);
            } else {
                expected["base64"] = json!(STANDARD.encode(part));
            }
            assert_eq!(frame, serde_json::to_vec(&expected).unwrap());
        }
    }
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
        // Amortize kqueue and pipe reads without increasing the size of an event.
        for (i, part) in chunk[..send].chunks(CHUNK).enumerate() {
            output(frame, id, offset + (i * CHUNK) as u64, stream, part)?;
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

fn flush_queued(queued: &mut Vec<u8>) -> io::Result<()> {
    write_all(queued)?;
    queued.clear();
    Ok(())
}

fn reject(queued: &mut Vec<u8>, id: Option<u32>, error: impl ToString) -> io::Result<()> {
    flush_queued(queued)?;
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

#[derive(Serialize)]
struct ReadRequest<T> {
    id: u32,
    reads: T,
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

// Keep diagnostics and extensions on serde without encoding earlier rows twice.
fn plain_row(row: &Value) -> Option<(&'static str, &str, u64)> {
    let obj = row.as_object().filter(|obj| obj.len() == 2)?;
    let status = obj.get("status")?.as_u64()?;
    let (key, text) = match obj.get("out") {
        Some(value) => ("out", value.as_str()?),
        None => ("out_hex", obj.get("out_hex")?.as_str()?),
    };
    Some((key, text, status))
}

enum ReadReply {
    #[cfg(target_arch = "aarch64")]
    Frame(Vec<u8>),
    #[cfg(target_arch = "aarch64")]
    Sent(io::Result<()>),
    Parsed(Value),
}

// JCore keeps the reply live until decode returns. Submit it between the
// header and newline in one syscall instead of copying it into a second Vec.
#[cfg(target_arch = "aarch64")]
fn send_reply(id: u32, bytes: &[u8]) -> io::Result<()> {
    // The fixed envelope and ten decimal digits of a u32 fit in 64 bytes.
    let mut header = [0; 64];
    let mut rest = &mut header[..];
    write!(rest, r#"{{"event":"done","id":{id},"ok":true,"reply":"#)?;
    let used = 64 - rest.len();
    send_parts([&header[..used], bytes, b"}\n"])
}

#[cfg(target_arch = "aarch64")]
fn send_parts<const N: usize>(parts: [&[u8]; N]) -> io::Result<()> {
    let vectors = parts.map(|p| libc::iovec {
        iov_base: p.as_ptr().cast_mut().cast(),
        iov_len: p.len(),
    });
    if queue::stopping() {
        return Err(io::Error::other("interrupted"));
    }
    // SAFETY: writev reads only these live slices and retains nothing.
    let n = unsafe { libc::writev(1, vectors.as_ptr(), vectors.len() as _) };
    if n == 0 {
        return Err(io::ErrorKind::WriteZero.into());
    }
    if n < 0 {
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::Interrupted {
            return Err(err);
        }
    }
    finish_reply(parts, n.max(0) as usize, write_all)
}

#[cfg(target_arch = "aarch64")]
fn finish_reply<const N: usize>(
    parts: [&[u8]; N],
    mut sent: usize,
    mut write: impl FnMut(&[u8]) -> io::Result<()>,
) -> io::Result<()> {
    for part in parts {
        if sent < part.len() {
            write(&part[sent..])?;
        }
        sent = sent.saturating_sub(part.len());
    }
    Ok(())
}

#[cfg(all(test, target_arch = "aarch64"))]
#[test]
fn short_write_resumes_in_each_part_of_a_reply() {
    let parts: [&[u8]; 3] = [b"header", b"large reply", b"}\n"];
    let all = parts.concat();
    for sent in 0..=all.len() {
        let mut buf = all[..sent].to_vec();
        finish_reply(parts, sent, |p| {
            buf.extend_from_slice(p);
            Ok(())
        })
        .unwrap();
        assert_eq!(buf, all);
    }
    assert!(finish_reply(parts, 1, |_| Err(io::ErrorKind::BrokenPipe.into())).is_err());
}

fn decode_reply(_id: u32, _reads: &Value, bytes: &[u8]) -> serde_json::Result<ReadReply> {
    #[cfg(target_arch = "aarch64")]
    if let Some(rows) = _reads.as_array() {
        if bytes.len() >= CHUNK {
            if success_rows(_id, bytes, rows.len(), |_, _| Some(())).is_some() {
                return Ok(ReadReply::Sent(send_reply(_id, bytes)));
            }
        } else if let Some(frame) = success_frame(_id, bytes, rows.len()) {
            return Ok(ReadReply::Frame(frame));
        }
    }
    serde_json::from_slice(bytes).map(ReadReply::Parsed)
}

// Only forward an exact, canonical success envelope. Validate the string
// before embedding it in JSONL. Leave extensions and noncanonical escapes to serde.
#[cfg(target_arch = "aarch64")]
fn short_escapes<const PAIRS: bool>(text: &[u8]) -> usize {
    use std::arch::aarch64::*;
    let mut used = 0;
    // SAFETY: NEON is standard on Apple Silicon. Every load covers a full block.
    unsafe {
        let mut previous = vdupq_n_u8(0);
        for block in text[..text.len() - 16].chunks_exact(16) {
            let v = vld1q_u8(block.as_ptr());
            let slash = vceqq_u8(v, vdupq_n_u8(b'\\'));
            // A doubled backslash quotes only its second byte. Leave longer
            // runs to the scalar loop, including runs crossing a block boundary.
            let prev = vextq_u8::<15>(previous, slash);
            let pair = if PAIRS {
                vandq_u8(prev, vextq_u8::<14>(previous, slash))
            } else {
                vdupq_n_u8(0)
            };
            let quoted = vbicq_u8(prev, pair);
            let quote = vceqq_u8(v, vdupq_n_u8(b'"'));
            let simple = vorrq_u8(
                vceqq_u8(v, vdupq_n_u8(b'n')),
                vorrq_u8(vceqq_u8(v, vdupq_n_u8(b't')), vceqq_u8(v, vdupq_n_u8(b'r'))),
            );
            let bad = vorrq_u8(
                vorrq_u8(vcltq_u8(v, vdupq_n_u8(32)), vandq_u8(pair, slash)),
                vorrq_u8(
                    vbicq_u8(quote, quoted),
                    vbicq_u8(
                        quoted,
                        vorrq_u8(
                            if PAIRS { slash } else { vdupq_n_u8(0) },
                            vorrq_u8(quote, simple),
                        ),
                    ),
                ),
            );
            if vmaxvq_u8(bad) != 0 {
                break;
            }
            previous = slash;
            used += 16;
        }
    }
    used - usize::from(used != 0 && text[used - 1] == b'\\' && (!PAIRS || text[used - 2] != b'\\'))
}

#[cfg(target_arch = "aarch64")]
fn string_end(text: &[u8]) -> Option<usize> {
    // A closing quote plus the row suffix may leave fewer than 16 bytes.
    if text.len() < 16 {
        return text.starts_with(b"\"").then_some(0);
    }
    let prefix = if text.len() >= 256
        && escape_mask(text).count_ones() + escape_mask(&text[16..]).count_ones() >= 4
    {
        // Keep ordinary JSON on the smaller loop. Retry only the unverified
        // suffix when an escaped path interrupts a long string.
        let first = short_escapes::<false>(text);
        if text.len() - first >= 64 {
            first + short_escapes::<true>(&text[first..])
        } else {
            first
        }
    } else {
        0
    };
    let text = &text[prefix..];
    let mut checked = 0;
    for i in (0..text.len()).step_by(16) {
        let base = i.min(text.len() - 16);
        let mut mask = escape_mask(&text[base..]);
        while mask != 0 {
            let at = base + mask.trailing_zeros() as usize / 4;
            mask &= mask - 1;
            if at < checked {
                continue;
            }
            if text[at] == b'"' {
                return Some(prefix + at);
            }
            if text[at] != b'\\' {
                return None;
            }
            checked = match text.get(at + 1)? {
                b'"' | b'\\' | b'n' | b'r' | b't' | b'b' | b'f' => at + 2,
                // Only lowercase control escapes without a shorter JSON spelling.
                // This covers NUL-separated paths and ANSI sequences.
                b'u' => match text.get(at + 2..at + 6)? {
                    [b'0', b'0', b'0', b'0'..=b'7' | b'b' | b'e' | b'f']
                    | [b'0', b'0', b'1', b'0'..=b'9' | b'a'..=b'f'] => at + 6,
                    _ => return None,
                },
                _ => return None,
            };
        }
    }
    None
}

#[cfg(all(test, target_arch = "aarch64"))]
#[test]
fn dense_strings_validate_across_blocks() {
    for padding in 0..32 {
        let head = format!("{}{}", r#"\n\"\t\r"#.repeat(40), "x".repeat(padding));
        for tail in [r#"\""#, r#"\\"#, r#"\\\""#, r#"\u001b"#, r#"\n"#, "東京"] {
            let value = format!("{head}{tail}{}", "x".repeat(32));
            let bytes = format!("{value}\" trailing bytes here");
            assert_eq!(string_end(bytes.as_bytes()), Some(value.len()));
        }
        for bad in ["\n", "\0", r#"\z"#, r#"\u00ff"#, r#"\/"#] {
            let bytes = format!("{head}{bad}{}\" trailing bytes here", "x".repeat(32));
            assert_eq!(string_end(bytes.as_bytes()), None);
        }
        let end = format!("{head}\\\\\" trailing bytes here");
        assert_eq!(string_end(end.as_bytes()), Some(head.len() + 2));
    }
}

#[cfg(all(test, target_arch = "aarch64"))]
#[test]
fn escaped_paths_do_not_hide_closing_quotes() {
    for pad in 0..32 {
        let path = format!("{}{}", r#"lib\\src\\file\n"#.repeat(32), "x".repeat(pad));
        for count in 1..=35 {
            let end = format!("{path}{}\"more\" trailing bytes here", "\\".repeat(count));
            let want = path.len() + count + if count % 2 == 1 { 5 } else { 0 };
            assert_eq!(string_end(end.as_bytes()), Some(want));
        }
        assert!(short_escapes::<true>(path.as_bytes()) >= path.len() - 32);
    }
}

#[cfg(target_arch = "aarch64")]
fn success_rows<'a>(
    id: u32,
    bytes: &'a [u8],
    rows: usize,
    mut visit: impl FnMut(usize, &'a [u8]) -> Option<()>,
) -> Option<()> {
    simdutf8::basic::from_utf8(bytes).ok()?;
    let mut digits = [0; 10];
    let mut out = &mut digits[..];
    write!(out, "{id}").ok()?;
    let used = 10 - out.len();
    let mut rest = bytes
        .strip_prefix(br#"{"id":"#)?
        .strip_prefix(&digits[..used])?
        .strip_prefix(br#","results":["#)?;
    for i in 0..rows {
        if i != 0 {
            rest = rest.strip_prefix(b",")?;
        }
        let start = rest;
        let text = rest
            .strip_prefix(br#"{"out":""#)
            .or_else(|| rest.strip_prefix(br#"{"out_hex":""#))?;
        rest = text[string_end(text)?..].strip_prefix(br#"","status":0}"#)?;
        visit(i, &start[..start.len() - rest.len()])?;
    }
    if rows == 0 || rest != b"]}" {
        return None;
    }
    Some(())
}

#[cfg(target_arch = "aarch64")]
fn batch_parts<'a>(
    bytes: &'a [u8],
    ids: &[u32],
    headers: &'a mut [[u8; 96]; BATCH],
) -> Option<[&'a [u8]; BATCH * 3]> {
    // Validate even the last row before writing anything. Unused slots
    // stay empty for batches shorter than four.
    let mut parts: [&[u8]; BATCH * 3] = [&[]; BATCH * 3];
    let mut headers = headers.iter_mut();
    success_rows(0, bytes, ids.len(), |i, row| {
        let id = ids[i];
        let header = headers.next()?;
        let mut out = &mut header[..];
        write!(
            out,
            r#"{{"event":"done","id":{id},"ok":true,"reply":{{"id":{id},"results":["#
        )
        .ok()?;
        let used = 96 - out.len();
        parts[i * 3] = &header[..used];
        parts[i * 3 + 1] = row;
        parts[i * 3 + 2] = b"]}}\n";
        Some(())
    })?;
    Some(parts)
}

#[cfg(target_arch = "aarch64")]
fn success_frame(id: u32, bytes: &[u8], rows: usize) -> Option<Vec<u8>> {
    success_rows(id, bytes, rows, |_, _| Some(()))?;
    let mut frame = Vec::with_capacity(bytes.len() + 64);
    write!(frame, r#"{{"event":"done","id":{id},"ok":true,"reply":"#).ok()?;
    frame.extend_from_slice(bytes);
    frame.push(b'}');
    Some(frame)
}

#[cfg(all(test, target_arch = "aarch64"))]
#[test]
fn single_reply_requires_a_complete_canonical_string() {
    for n in 512..545 {
        let text = "x".repeat(n) + "\n\\\"東京\t\r";
        for key in ["out", "out_hex"] {
            let reply = json!({"id":17,"results":[{(key):text,"status":0}]});
            let bytes = serde_json::to_vec(&reply).unwrap();
            let expected = json!({"event":"done","id":17,"ok":true,"reply":reply});
            assert_eq!(
                success_frame(17, &bytes, 1).unwrap(),
                serde_json::to_vec(&expected).unwrap()
            );
            assert!(success_frame(1, &bytes, 1).is_none());
            for bad in [b'\n', b'\r', 0, b'"', b'\\', 255] {
                let mut broken = bytes.clone();
                broken[n] = bad;
                assert!(success_frame(17, &broken, 1).is_none());
            }
        }
    }
    for tail in [
        "\\",
        "\\u000a",
        "\\u001B",
        "\\u0020",
        "\\u00ff",
        "\\u001",
        "\\/",
        "\\z",
        "\",\"other\":\"",
    ] {
        let s = format!(
            r#"{{"id":1,"results":[{{"out":"{}{tail}","status":0}}]}}"#,
            "x".repeat(512)
        );
        assert!(success_frame(1, s.as_bytes(), 1).is_none());
    }
}

#[cfg(all(test, target_arch = "aarch64"))]
#[test]
fn canonical_controls_are_forwarded_verbatim() {
    for offset in 0..16 {
        let mut text = "x".repeat(offset);
        text.extend((0..32).map(char::from));
        text.push_str("東京\0a\nb\0");
        let reply = json!({"id":42,"results":[{"out":text,"status":0}]});
        let bytes = serde_json::to_vec(&reply).unwrap();
        let expected = json!({"event":"done","id":42,"ok":true,"reply":reply});
        assert_eq!(
            success_frame(42, &bytes, 1).unwrap(),
            serde_json::to_vec(&expected).unwrap()
        );
    }
}

#[cfg(all(test, target_arch = "aarch64"))]
#[test]
fn multi_reply_requires_exact_rows_and_status() {
    for n in 0..48 {
        let a = "a".repeat(n) + "\\\"\t\r\n東京";
        let b = "x".repeat(512) + "\x1b[31merror\x1b[0m";
        let reply = json!({"id":14,"results":[{"out":a,"status":0},{"out_hex":b,"status":0}]});
        let bytes = serde_json::to_vec(&reply).unwrap();
        let wrapped = json!({"event":"done","id":14,"ok":true,"reply":reply});
        assert_eq!(
            success_frame(14, &bytes, 2).unwrap(),
            serde_json::to_vec(&wrapped).unwrap()
        );
        for count in [0, 1, 3] {
            assert!(success_frame(14, &bytes, count).is_none());
        }
        for i in 0..bytes.len() {
            let mut broken = bytes.clone();
            broken[i] = b'\n';
            assert!(success_frame(14, &broken, 2).is_none());
        }
        for i in 0..2 {
            let mut bad = reply.clone();
            bad["results"][i]["status"] = json!(1);
            assert!(success_frame(14, &serde_json::to_vec(&bad).unwrap(), 2).is_none());
        }
    }
}

#[cfg(all(test, target_arch = "aarch64"))]
#[test]
fn batch_preserves_ids_and_rejects_late_errors() {
    let ids = [9, u32::MAX, 0];
    let mut rows =
        json!([{"out":"x\n","status":0},{"out_hex":"00","status":0},{"out":"\"\\東京","status":0}]);
    let bytes = serde_json::to_vec(&json!({"id":0,"results":rows})).unwrap();
    let mut headers = [[0; 96]; BATCH];
    let parts = batch_parts(&bytes, &ids, &mut headers).unwrap();
    let frame = parts.concat();
    let expected = ids
        .iter()
        .enumerate()
        .map(|(i, id)| {
            json!({"id":id,"event":"done","ok":true,"reply":{"id":id,"results":[rows[i]]}})
                .to_string()
        })
        .collect::<Vec<_>>()
        .join("\n");
    assert_eq!(frame, (expected + "\n").as_bytes());
    for sent in 0..=frame.len() {
        let mut rest = Vec::new();
        finish_reply(parts, sent, |bytes| rest.write_all(bytes)).unwrap();
        assert_eq!(rest, frame[sent..]);
    }
    rows[2]["out"] = json!("");
    let empty = serde_json::to_vec(&json!({"id":0,"results":rows})).unwrap();
    assert!(batch_parts(&empty, &ids, &mut headers).is_some());
    rows[2]["status"] = json!(1);
    let bad = serde_json::to_vec(&json!({"id":0,"results":rows})).unwrap();
    assert!(batch_parts(&bad, &ids, &mut headers).is_none());
}

fn read_frame(id: u32, ok: bool, rows: &[Value]) -> Option<Vec<u8>> {
    let (_, first, _) = plain_row(rows.first()?)?;
    if first.len() < 512 {
        return None;
    }
    let mut frame = Vec::with_capacity(first.len() + 128);
    write!(
        frame,
        r#"{{"event":"done","id":{id},"ok":{ok},"reply":{{"id":{id},"results":["#
    )
    .ok()?;
    for (index, row) in rows.iter().enumerate() {
        if index != 0 {
            frame.push(b',');
        }
        if let Some((key, text, status)) = plain_row(row) {
            write!(frame, r#"{{"{key}":"#).ok()?;
            quoted(&mut frame, text).ok()?;
            write!(frame, r#","status":{status}}}"#).ok()?;
        } else {
            serde_json::to_writer(&mut frame, row).ok()?;
        }
    }
    frame.extend_from_slice(b"]}}");
    Some(frame)
}

#[test]
fn read_frames_preserve_escapes_status_and_extensions() {
    let mut rows = vec![
        json!({"status":0,"out":"\\\"\r\n\0東京".repeat(256)}),
        json!({"status":1,"out_hex":"ff00"}),
    ];
    for len in [1, 2] {
        let id = u32::MAX;
        let results = &rows[..len];
        let ok = len == 1;
        let expected = ReadDone {
            id,
            ok,
            reply: ReadRow { id, results },
        };
        assert_eq!(
            read_frame(id, ok, results).unwrap(),
            serde_json::to_vec(&expected).unwrap()
        );
    }
    rows[1]["extra"] = json!(true);
    rows.push(json!({"error":"failed"}));
    let expected = ReadDone {
        id: 1,
        ok: false,
        reply: ReadRow {
            id: 1,
            results: &rows,
        },
    };
    assert_eq!(
        read_frame(1, false, &rows).unwrap(),
        serde_json::to_vec(&expected).unwrap()
    );
    assert!(read_frame(1, false, &[]).is_none());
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
    fn request(&mut self, frame: &[u8], queued: &mut Vec<u8>) -> io::Result<()> {
        // Serde's internally tagged enum also accepts positional arrays.
        // Only an explicit JSON object may authorize a run or cancellation.
        if frame.trim_ascii_start().first() != Some(&b'{') {
            return reject(queued, None, "expected a JSON object");
        }
        let request = match serde_json::from_slice(frame) {
            Ok(v) => v,
            Err(err) => return reject(queued, None, err),
        };
        let task = match request {
            Request::Cancel { id } => {
                flush_queued(queued)?;
                if let Some(job) = self.running.get_mut(&id) {
                    if let Err(e) = job.cancel() {
                        return reject(queued, Some(id), e);
                    }
                    return Ok(());
                }
                if let Some(i) = self.waiting.iter().position(|t| t.id == id) {
                    self.waiting.remove(i);
                    return self.stop(id, "canceled before start");
                }
                return reject(queued, Some(id), "no pending or running job");
            }
            Request::Run { id, argv, after } => {
                if argv.is_empty()
                    || argv.len() > 1024
                    || !Path::new(&argv[0]).is_absolute()
                    || argv.iter().any(|a| a.contains('\0'))
                {
                    return reject(
                        queued,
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
                    return reject(queued, Some(id), "JCore disabled");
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
            return reject(queued, Some(id), "expected a new positive id");
        }
        if self.outcomes.len() == 65536 || self.waiting.len() >= 1024 {
            return reject(queued, Some(id), "job limit exceeded");
        }
        if task.after.len() > 100 || task.after.iter().any(|d| !self.outcomes.contains_key(d)) {
            return reject(
                queued,
                Some(id),
                "after expects at most 100 previously accepted IDs",
            );
        }
        self.outcomes.insert(id, None);
        self.waiting.push_back(task);
        writeln!(queued, r#"{{"event":"queued","id":{id}}}"#)
    }

    fn stop(&mut self, id: u32, error: impl ToString) -> io::Result<()> {
        self.outcomes.insert(id, Some(false));
        emit(json!({"event":"done","id":id,"ok":false,"status":null,"error":error.to_string()}))
    }

    fn read_done(&mut self, id: u32, results: &[Value], reply: Option<&Value>) -> io::Result<()> {
        let ok = !results.is_empty() && results.iter().all(|row| row["status"] == 0);
        self.outcomes.insert(id, Some(ok));
        if reply.is_none_or(|v| v.as_object().is_some_and(|o| o.len() == 2) && v["id"] == id)
            && let Some(mut frame) = read_frame(id, ok, results)
        {
            return write_frame(&mut frame);
        }
        match reply {
            Some(reply) => emit(ReadDone { id, ok, reply }),
            None => emit(ReadDone {
                id,
                ok,
                reply: ReadRow { id, results },
            }),
        }
    }

    // Work is already queued. Never pull a read across a program or dependency.
    fn batch_reads(&mut self, at: usize) -> io::Result<bool> {
        let mut commands = Vec::new();
        let mut ids = [0; BATCH];
        for task in self.waiting.range(at..).take(ids.len()) {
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
            ids[commands.len()] = task.id;
            commands.push(cmd);
        }
        if commands.len() < 2 {
            return Ok(false);
        }
        let request = serde_json::to_vec(&ReadRequest {
            id: 0,
            reads: &commands,
        })?;
        if request.len() > FRAME {
            return Ok(false);
        }
        let reply = match self.config.core.as_mut().unwrap().decode(request, |bytes| {
            #[cfg(target_arch = "aarch64")]
            if let Some(parts) = batch_parts(bytes, &ids[..commands.len()], &mut [[0; 96]; BATCH]) {
                return Ok(ReadReply::Sent(send_parts(parts)));
            }
            serde_json::from_slice(bytes).map(ReadReply::Parsed)
        }) {
            #[cfg(target_arch = "aarch64")]
            Ok(ReadReply::Sent(result)) => {
                result?;
                for _ in 0..commands.len() {
                    let id = self.waiting.remove(at).unwrap().id;
                    self.outcomes.insert(id, Some(true));
                }
                return Ok(true);
            }
            #[cfg(target_arch = "aarch64")]
            Ok(ReadReply::Frame(_)) => unreachable!(),
            Ok(ReadReply::Parsed(reply)) => reply,
            Err(_) => return Ok(false),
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
            self.read_done(id, results, None)?;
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
                        match self.config.core.as_mut().unwrap().decode(
                            serde_json::to_vec(&ReadRequest { id, reads: &reads })?,
                            |bytes| decode_reply(id, &reads, bytes),
                        ) {
                            #[cfg(target_arch = "aarch64")]
                            Ok(ReadReply::Frame(mut frame)) => {
                                self.outcomes.insert(id, Some(true));
                                write_frame(&mut frame)?;
                            }
                            #[cfg(target_arch = "aarch64")]
                            Ok(ReadReply::Sent(result)) => {
                                result?;
                                self.outcomes.insert(id, Some(true));
                            }
                            Ok(ReadReply::Parsed(reply)) => {
                                let results = reply["results"]
                                    .as_array()
                                    .map(Vec::as_slice)
                                    .unwrap_or_default();
                                self.read_done(id, results, Some(&reply))?;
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
        let mut input = [0; 4 * CHUNK];
        let mut line = Vec::new();
        let mut queued = Vec::new();
        let mut frame = Vec::new();
        let mut eof = false;
        let mut oversized = false;
        while !eof || !self.running.is_empty() || !self.waiting.is_empty() {
            match self.queue.wait()? {
                Event::Shutdown => return Err(io::Error::other("interrupted")),
                Event::Input => {
                    // SAFETY: fd 0 is only consumed here. No line reader can
                    // block cancellation or a child on a partial request.
                    let n = unsafe { libc::read(0, input.as_mut_ptr().cast(), CHUNK) };
                    if n < 0 {
                        return Err(io::Error::last_os_error());
                    }
                    if n == 0 {
                        eof = true;
                        self.queue.stop_input()?;
                        if !line.is_empty() || oversized {
                            reject(&mut queued, None, "incomplete request")?;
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
                                reject(&mut queued, None, "request exceeds 64 KiB")?;
                            } else {
                                self.request(&line, &mut queued)?;
                            }
                            line.clear();
                            oversized = false;
                        }
                    }
                    // Never wait for more input or start a job with acknowledgments pending.
                    flush_queued(&mut queued)?;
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
    if matches!(words.as_slice(), [flag] if flag == "--version") {
        return match writeln!(io::stdout(), "jterm-jobs {}", env!("CARGO_PKG_VERSION")) {
            Ok(()) => ExitCode::SUCCESS,
            Err(_) => ExitCode::from(2),
        };
    }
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

#[cfg(all(test, target_arch = "aarch64"))]
#[test]
fn short_replies_take_only_the_validated_path() {
    let reads = json!([["head", "file"]]);
    for text in ["", "a", "東京", "file\n", "\x1b[31m", "\\\""] {
        let reply = json!({"id":1,"results":[{"out":text,"status":0}]});
        let bytes = serde_json::to_vec(&reply).unwrap();
        let ReadReply::Frame(frame) = decode_reply(1, &reads, &bytes).unwrap() else {
            panic!()
        };
        assert_eq!(
            frame,
            serde_json::to_vec(&json!({"event":"done","id":1,"ok":true,"reply":reply})).unwrap()
        );
        assert!(matches!(
            decode_reply(2, &reads, &bytes),
            Ok(ReadReply::Parsed(_))
        ));
    }
}
