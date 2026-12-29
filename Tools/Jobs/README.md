# JTerm background jobs

JTerm runs programs with your file permissions and applies no filename filter. The read-only JUtils MCP server enforces its own private-path restrictions.

`make` builds the app and both universal macOS helpers. `make jobs` builds the standalone runner alone. It replaces `.build/jterm-jobs` only after checking both architectures and the signature. Existing sessions continue on their original version. No app, installation or shell configuration is required. Use `run` or `sh` for a few commands in one call. Use the JSON session for live output, cancellation and dependencies. It reads JSON lines from stdin, emits JSON lines on stdout and sends fatal diagnostics to stderr.

Keep MCP frames off the human-readable `run` and `sh` routes. Use the approved server directly or a trusted `jterm-exec` launcher to preserve its byte stream. Even `--limit 0` includes headings, waits for completion and can add a newline.

Use pipes for MCP even under heavy load. A PTY can echo input or translate line endings. The app's adaptive PTY reader has no role in this path. With the three tools installed, run `python3 -I "$HOME/.local/share/jude-tools/JUtils/scripts/check-agent-tools.py"` to verify a read through `jterm-exec` and the JUtils MCP server.

## Several commands in one call

```text
jterm-jobs run [--jobs N] [--limit BYTES] [--tail LINES] COMMAND [ARG ...] ::: COMMAND [ARG ...] ...
jterm-jobs sh [--jobs N] [--limit BYTES] [--tail LINES] 'SHELL LINE' 'SHELL LINE' ...
```

```console
$ jterm-jobs run --jobs 4 wc -l App.m ::: ls /nope ::: git status --short
== 1/3 exit 0, 0.0 s: wc -l App.m
    1291 App.m
== 2/3 exit 1, 0.0 s: ls /nope
ls: /nope: No such file or directory
== 3/3 exit 0, 0.0 s: git status --short
== 3 jobs, 3 at once, 0.0 s, FAILED 2 (exit 1)
```

- `run` starts programs directly and finds them through `PATH`. There is no shell, so pipes and `&&` need `sh`. An argument that is exactly `:::` cannot be passed.
- `sh` runs each argument as one shell line, with `~/.local/bin/jbash` when it is installed and `/bin/bash` otherwise. A line sees exported variables, not functions or plain variables of the calling shell. In double quotes the calling shell fills them in: `L=/path/lease.py; jterm-jobs sh "python3 '$L' make test"`.
- All jobs run, also after a failure. Results print in the given order as soon as their turn comes. stdout and stderr of a job are joined in the order they were written.
- The exit status is that of the first failed job in the given order, 0 when all succeed. A signal counts as 128 plus its number, a missing program as 127, another start failure as 126. A usage error is 2.
- Pass `--jobs N` once, before or after `run` or `sh`. Without `--jobs`, the width is the number of cores minus the current load, at most 32. A busy Mac still runs a quarter of its cores at once, never fewer than 4, because jobs often only wait. Give a small number to jobs that use several cores themselves.
- `--limit` is the output for the whole call, 24,000 bytes by default and at least 1,000 per job. A job over its share shows its start and end, and the reply names a private file (0600) below `TMPDIR` with all of it. The file stays until you or macOS remove it. `--limit 0` shows everything and saves nothing.
- `--tail N` shows the last N lines of a job that succeeds and saves the rest the same way. A failed job keeps its usual report. `--tail 0` leaves only the heading and the file. The rest is saved with `--limit 0` too. If the lines exceed the limit or the rest cannot be saved, the usual report appears.
- Do not pipe the call into `head`. When `head` closes the pipe, unfinished jobs are stopped, and the shell reports the status of `head`, usually 0. Use a small `--limit`.
- Stdin is `/dev/null`. A job ends when its output closes, so a server left in the background keeps the call open. INT, HUP or TERM ends the jobs of the call.

## JSON session

```text
.build/jterm-jobs [--jobs 1..100] [--logs /absolute/dir [--preview BYTES]] [--no-jcore | --jcore /absolute/libjcore.dylib]
```

Use `jterm-jobs --jobs 4` for programs, in-process reads or both. The default loads JCore at the first runnable `read`. `ready.jcore` means the runner accepts reads. Check `done.ok` because discovery or loading can still fail. Use `--no-jcore` to disable reads or `--jcore` to require a trusted absolute path at startup. The options conflict.

## Session contract

The runner can combine up to four queued single-file reads into one JCore call. It stops at a program, an explicit batch or a dependency. Results still arrive as separate `done` events with the original IDs. Use `after` for any read that depends on a write.

1. Check `ready.jobs` for the actual capacity. By default the runner uses half the available logical CPUs, rounded up and capped at 32. The file descriptor limit can reduce a requested width, especially with logs. The limit counts direct jobs. Set a lower value for children that run parallel work of their own.
2. Write and flush one UTF-8 JSON object per line, at most 64 KiB including LF. Arrays, duplicate request fields and incomplete lines are rejected. IDs are unique positive 32-bit integers. A session accepts 65,536 jobs with at most 1,024 waiting.
3. Match `queued`, `started`, `output` and `done` by `id`. Jobs may interleave. A rejected request produces `error`, possibly with a null ID. `after` holds up to 100 previously accepted IDs. Jobs wait for all dependencies to succeed. A failed dependency prevents launch.
4. Close stdin to drain the queue. Exit 0 means the protocol finished. Check **each job's** `done.ok`, including skipped tasks. Startup, transport and storage failures can terminate the session with status 2. Treat unfinished work as unresolved. Check external side effects before retrying.
5. For cancellation send `{"op":"cancel","id":1}` and wait for the result. The runner skips a queued job or sends SIGKILL to the owned process group until its leader is reaped. Closing the event pipe or sending INT, HUP or TERM initiates shutdown. Detached descendants may survive. A descendant holding an output pipe open can delay completion. Cancellation cannot undo writes.

Drain stdout and stderr while sending requests. If the event pipe fills, the runner waits for space before reading more requests, including cancellations. Resume reading to continue. If the reader cannot recover, close the event pipe or send TERM to the runner and wait for exit. Shutdown can leave a partial final frame.

## Executables and output

```jsonl
{"op":"run","id":1,"argv":["/usr/bin/head","-n","1","Engine.rs"]}
{"op":"run","id":2,"argv":["/usr/bin/wc","-l","Engine.rs"],"after":[1]}
```

The host must approve the complete command and each read. Run a separate process per checkout, sandbox and permission boundary. Never give an untrusted client the request pipe. Each child inherits the runner's working directory, environment and permissions. The first argv word must be an absolute executable path. The maximum is 1,024 words including that path. There is no shell parsing or PATH lookup. Stdin is `/dev/null`. Commands requiring input or a TTY should use a different interface.

Successful launches emit `started`. Each `output` event carries `stream` (`stdout` or `stderr`), a zero-based byte `offset` and either `text` or `base64`. Convert text to UTF-8 or decode base64, then concatenate per stream. Chunks can split code points and lines. Ordering across streams is unspecified. A child may buffer its own output.

`done` reports the exit `status` or terminating `signal`, `canceled`, `stdout_bytes`, `stderr_bytes`, `truncated` and `elapsed_us` from launch through drain. If a task never starts, `status` is null and `error` describes the failure.

A JSON session stores no logs by default. For approved retention, pass `--logs` with a trusted existing parent directory. The runner creates a private session directory (0700) named in `ready.logs`. Files `ID.stdout` and `ID.stderr` (0600) contain raw output and persist until the caller removes them. Account for secrets and disk usage. Optional `--preview N` limits the streamed bytes per stream, including zero, while full logs continue to disk.

## In-process reads

```jsonl
{"op":"read","id":3,"reads":[["head","-n","1","Engine.rs"],["understand","Tools/Jobs/src","dispatch"]]}
```

Use `read` when `ready.jcore` is true. Both JBash sessions and JTerm jobs automatically look for the [JUtils](https://github.com/JudeMurphy/JUtils) library at `~/.local/lib/libjcore.dylib` under the account home on macOS. The file must belong to the user. Directories through the home must belong to the user or root. No symlinks or group or other write bits are allowed. Discovery skips mismatched IDs, `DYLD_*` environments and isolated homes without a library. `HOME` can rule out a missing file. Only the account database supplies the path.

In a mixed batch the account lookup can overlap independent launches. A later independent program may start before the first read completes. Use `after` whenever order matters. On the first runnable read the host checks the installation, verifies native loadability through the open descriptor, loads the library and resolves the four v1 symbols for open, read, free and close. Under simultaneous launches macOS can return false on the first preflight. The runner makes up to three preflight checks against the same open descriptor, yielding between failures. It requires a positive result before calling the loader once. Initializers can run before symbol checks. A missing symbol closes the handle. If initialization fails, the read and subsequent reads fail without retrying the load. Programs can still run. A host can still require a reviewed library with `--jcore` and an absolute path. Explicit errors stop startup. Keep libraries outside projects and verify their provenance separately. Loading executes native code and symbol names alone cannot prove implementation safety. Never accept a library path from a request.

A read calls the [JUtils API](https://github.com/JudeMurphy/JUtils/blob/main/include/jcore.h) using one handle bound to the launch directory. Reads use the library's operation and size limits. Git, shell execution and writes are excluded from the read interface. Results appear directly in `done.reply` without child events or logs. Inspect the top-level error or every `results` entry. `ok` requires all zero statuses. Source context is advisory and may be incomplete. Verify definitions, callers, omitted files and current contents before editing.

Each read runs synchronously. A large index scan delays stream delivery and cancellation. Use a separate approved session for reads that might stall a latency-sensitive build. Log preview limits apply only to external programs.

## Verify

To check that MCP grid inspection preserves the response bytes, run this from the JTerm checkout with the trusted JUtils worker installed. It compares a direct worker with the same worker launched through `jterm-exec`. Both read `Benchmarks/Grid.m`, `Renderer.m`, `Benchmarks/rows.py`, `Benchmarks/grid.py`, `Terminal.c` and `Tests.c` over pipes in a single request. The last three reads locate the one-line history benchmark, the compact scrollback callback and both history checks. The test verifies six successful statuses and identical MCP frames. Keep MCP on pipes so the terminal parser never receives the protocol bytes.

```sh
make test-agent
JUTILS_AGENT="$HOME/.local/bin/jutils-agent" .build/exec-test --ignored grid_inspection_preserves_mcp_frames
```

Run `make test-jobs` from the JTerm checkout. To include the integration test on a host with JCore installed, run the following after `make`.

```sh
JTERM_JOBS="$PWD/.build/jterm-jobs" cargo test --locked --manifest-path Tools/Jobs/Cargo.toml \
  --target-dir .build/jobs --test session -- --include-ignored
```

See the [workload, results and reproduction commands](../../docs/guide.md#background-job-throughput).
