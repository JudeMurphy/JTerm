# JTerm background jobs

`make` builds the app and both universal macOS helpers. `make jobs` builds the standalone runner alone. Use it with pipes in an approved working directory. It reads JSON lines from stdin, emits JSON lines on stdout and sends fatal diagnostics to stderr. No app, installation or shell configuration is required.

```text
.build/jterm-jobs [--jobs 1..100] [--logs /absolute/dir [--preview BYTES]] [--jcore /absolute/libjcore.dylib]
```

## Session contract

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

No logs are stored by default. For approved retention, pass `--logs` with a trusted existing parent directory. The runner creates a private session directory (0700) named in `ready.logs`. Files `ID.stdout` and `ID.stderr` (0600) contain raw output and persist until the caller removes them. Account for secrets and disk usage. Optional `--preview N` limits the streamed bytes per stream, including zero, while full logs continue to disk.

## In-process reads

```jsonl
{"op":"read","id":3,"reads":[["head","-n","1","Engine.rs"],["understand","Tools/Jobs/src","dispatch"]]}
```

Use `read` when `ready.jcore` is true. Both JBash sessions and JTerm jobs automatically look for the [JUtils](https://github.com/JudeMurphy/JUtils) library at `~/.local/lib/libjcore.dylib` under the account home on macOS. The file must belong to the user. Directories through the home must belong to the user or root. No symlinks or group or other write bits are allowed. Discovery skips mismatched IDs, `DYLD_*` environments and isolated homes without a library. `HOME` can rule out a missing file. Only the account database supplies the path.

The host checks native loadability through the open descriptor, then loads the library and resolves the four v1 symbols for open, read, free and close. Initializers can run before symbol checks. A missing symbol closes the handle. An absent or incompatible installation leaves ordinary operations available and native reads disabled. A host can still require a reviewed library with `--jcore` and an absolute path. Explicit errors stop startup. Keep libraries outside projects and verify their provenance separately. Loading executes native code and symbol names alone cannot prove implementation safety. Never accept a library path from a request.

A read calls the [JUtils API](https://github.com/JudeMurphy/JUtils/blob/main/include/jcore.h) using one handle bound to the launch directory. Reads use the library's operation and size limits. Git, shell execution and writes are excluded from the read interface. Results appear directly in `done.reply` without child events or logs. Inspect the top-level error or every `results` entry. `ok` requires all zero statuses. Source context is advisory and may be incomplete. Verify definitions, callers, omitted files and current contents before editing.

Each read runs synchronously. A large index scan delays stream delivery and cancellation. Use a separate approved session for reads that might stall a latency-sensitive build. Log preview limits apply only to external programs.

## Verify

Run `make test-jobs` from the JTerm checkout. To include the integration test on a host with JCore installed, run the following after `make`.

```sh
JTERM_JOBS="$PWD/.build/jterm-jobs" cargo test --locked --manifest-path Tools/Jobs/Cargo.toml \
  --target-dir .build/jobs --test session -- --include-ignored
```

See the [workload, results and reproduction commands](../../docs/guide.md#background-job-throughput).
