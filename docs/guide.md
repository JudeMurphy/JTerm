# JTerm guide

<p align="center">
  <a href="#build-and-run">Install</a> ·
  <a href="#shortcuts">Shortcuts</a> ·
  <a href="#agent-skill">Agent skill</a> ·
  <a href="#performance">Benchmarks</a>
</p>

**A native macOS terminal with a Rust engine.** Press **⌘D** to follow a build below while inspecting errors above, or [stream jobs](#background-jobs) without opening a window.

![1.37× vs Ghostty. 24.5 MiB of output  ·  401,408 lines. JTerm processed 120.3 MiB/s, 1.35× Rio, 1.37× Ghostty, 2.26× kitty, 4.45× Apple Terminal. Separate runs on the same Mac. Four sessions each, one for Apple Terminal.](images/compare.svg)

**JTerm processed 401,408 lines in 203.70 ms** on the M4 MacBook Air. The test measures writes through the terminal’s cursor reply and excludes display latency. Rio and Ghostty responded faster on the [idle cursor test](#terminal-output-and-response).

<details>
<summary><strong>See the terminal test conditions and search times</strong></summary>

| M4 MacBook Air | JTerm median | Test details |
| --- | ---: | --- |
| [Process 24.5 MiB of output](#terminal-output-and-response) | **120.3 MiB/s** | 1.37× Ghostty · 4.45× Apple Terminal |
| [Find `src/lib.rs` among colored paths](#search-and-scrollback) | **0.095 ms** | First search across 4,096 saved rows and the screen |
| [Find `error` in multilingual output](#search-and-scrollback) | **0.578 ms** | First search, match on the last row |
| [Navigate a mixed build log](#search-and-scrollback) | **0.286 ms** | Eight forward and eight backward searches |

The [JTerm sessions](../Benchmarks/pty-current.csv) and [competitor sessions](../Benchmarks/earlier-terminals.csv) ran separately on the same Mac. The comparison uses four-session medians for JTerm, Rio 0.5.32, Ghostty 1.4.0 and kitty 0.51.1. Apple Terminal 2.15 had one reference run. Each app received the same 21 timed bursts on a 104 × 29 grid. [Review the conditions](../Verification.md#test-conditions) or [repeat the benchmark](#reproduce-the-benchmarks).

The Find tests measure JTerm alone and exclude keystrokes and drawing. [Run the path search](#time-a-path-search) from the checkout.

</details>

## JTerm 1.0.2

For many simultaneous workers returning large files, drain each event stream while jobs run. If output stalls, compare private Unix socket pairs with pipes on your workload. Small reads may see no benefit.

Run `jterm-jobs --version` or `jterm-exec --version` as the only argument to print the helper name and version. Neither invocation starts a job. For independent jobs, keep reading events until every accepted ID has a final result. The runner can send several queued acknowledgments in a single write. Split by newline and keep partial lines across reads. For project files use the [shared read-only MCP server](https://github.com/JudeMurphy/JUtils/blob/main/docs/worker.md#codex-and-claude-code).

## First launch permissions

The first time you open the JTerm app, choose which permissions you want to review. **Continue** dismisses setup without granting anything else. **Ask Next Time** brings it back on the next launch. Reopen it from **JTerm → Permissions…**.

After that, JTerm asks for Full Disk Access at every launch until it is on. **Open Settings…** takes you to the switch, **Not Now** asks again next time. macOS lets only you turn it on. Reopen JTerm afterwards.

Use **Request…** for Accessibility, Screen Recording, Input Monitoring, Camera or Microphone. macOS decides whether to prompt or direct you to settings. **Settings…** opens the privacy controls for Files & Folders, Full Disk Access, Automation and, on macOS 15 or later, Local Network. Some entries appear only after a command needs access to a folder, another app or a network device.

Commands run in JTerm may share its access. Full Disk Access can expose private messages and mail. Input Monitoring can expose keystrokes outside JTerm. You can use the terminal without enabling either permission. The headless tools never display this setup.

## Build and run

The [universal build](../Makefile) targets **macOS 11 or later** on Metal-capable Intel and Apple Silicon Macs. Both slices are native and require no Rosetta. Runtime tests used an M4 on macOS 26.6.2. Intel GPUs, other Apple Silicon chips and earlier macOS versions remain untested.

Install Xcode or the Command Line Tools and rustup. The repository pins Rust 1.100.0. The Rust engine links directly into the app. AppKit and Metal handle windows and drawing, and the bundled C libvterm handles terminal state and complex control sequences.

```sh
git clone https://github.com/JudeMurphy/JTerm.git
cd JTerm
rustup target add aarch64-apple-darwin x86_64-apple-darwin
make -j4
lipo -archs .build/JTerm.app/Contents/MacOS/JTerm
open .build/JTerm.app
```

For a helper-only update, run `make agent jobs` in the checkout. The build signs each helper in a private folder under `.build`, checks the Apple Silicon and Intel slices, verifies the signature and renames the file into place. Each replacement is independent. A failure leaves that helper's prior file in place. Both helpers carry Apple's hardening entitlement `com.apple.security.hardened-process.dyld-ro`. The loader's memory is then read-only, and on macOS 27 the loader needs fewer system calls at each start. Older systems ignore the entitlement. If your commands link into `.build`, keep that directory intact during upgrades.

The default build uses an ad hoc signature. For the [tested signing setup](../Verification.md#reliability-and-memory), run `security find-identity -v -p codesigning`, put the 40-character fingerprint of your chosen Apple Development identity on one line in `.signing-identity`, then run `make` again. Both app bundles use this Git-ignored file. Use a single `-` to return to ad hoc signing.

Launch the bundle with Finder or `open` so macOS registers it. To install, run `open .build` and drag `JTerm.app` into your Applications folder. To update a clean checkout, run `git pull --ff-only` and `make`, then quit JTerm and replace the installed copy. To roll back, quit the app and restore your saved bundle.

Each new session starts `/bin/zsh` as a login shell and reads your usual startup files. JTerm sets `TERM=xterm-256color`, `COLORTERM=truecolor` and `TERM_PROGRAM=JTerm`. Press **⌘I** to check the foreground process, terminal device, grid size, history usage and working directory.

### Run an agent without a terminal

For a tool that accepts an executable and arguments, launch it directly in the agent runner. When an integration needs a JTerm entry point for a background command, use [`jterm-exec`](../Tools/Exec.rs). It replaces itself with the requested executable via `execv`. It opens no window or PTY and never parses, renders or saves the output.

```sh
make -j4 agent
.build/jterm-exec /usr/bin/grep -nF literal_pattern Engine.rs > .build/matches.txt
```

Use an absolute path to a trusted executable and pass each argument separately. The target inherits the same PID, working directory, environment, sandbox and open streams. Supply pipes for noninteractive work. A terminal already attached to a stream stays attached. The launcher does no PATH search or shell expansion. A missing or relative program argument returns 2. If launch fails, a missing path returns 127 and other errors return 126. Once launched, the program determines status and signals.

For read-only work in Codex or Claude Code, use the approved [JUtils MCP server](https://github.com/JudeMurphy/JUtils/blob/main/docs/worker.md) directly when available. To inspect scheduling and cleanup together, call `jutils_understand` with `{"root":"Tools/Jobs/src","query":["dispatch","reap"]}`. Check each result against the source. Use `jutils_read` for file excerpts or mixed reads. JUtils MCP cannot launch jobs.

If the integration needs a launcher, set `JUTILS_AGENT` to the trusted worker's absolute path. Include a request ID with each group of reads so the host can match the reply.

```sh
LC_ALL=C .build/jterm-exec "$JUTILS_AGENT" <<'REQUESTS'
{"id":1,"reads":[["head","-n","1","Engine.rs"],["wc","-l","Engine.rs"]]}
{"id":2,"reads":[["head","-n","1","Makefile"]]}
REQUESTS
```

In a client, launch once, write and flush one JSON line, read one reply, then repeat. Close stdin to finish and check the exit status. Keep each worker inside one approved session and project. Check every operation against the agent’s permissions. Never grant unrestricted approval to a launcher. To opt out, remove the project’s launcher reference. No shell or agent settings change during the build.

### Background jobs

The JSON runner automatically groups up to four adjacent, independent JCore reads already in its queue. Each keeps its own ID and `done.ok`. Project searches reuse readers within the session. Use `after` to order a read after a successful write.

Use `jterm-jobs run --jobs 4` for argument lists or `jterm-jobs sh --jobs 4` for shell lines. Both accept `--jobs N` once, before or after the mode. With no mode, `jterm-jobs --jobs 4` reads JSON lines.

For a few commands in one call, use [`jterm-jobs run` or `jterm-jobs sh`](../Tools/Jobs/README.md#several-commands-in-one-call). Use a `jterm-jobs` JSON session for independent builds and tests that need live output, cancellation, concurrency limits or dependencies. The Rust runner uses one macOS event queue, with no terminal window, PTY or shared daemon. The example runs two checks concurrently. The third starts only when both succeed.

```sh
make jobs
.build/jterm-jobs --jobs 4 <<'JOBS'
{"op":"run","id":1,"argv":["/usr/bin/head","-n","1","Engine.rs"]}
{"op":"run","id":2,"argv":["/usr/bin/wc","-l","Engine.rs"]}
{"op":"run","id":3,"argv":["/usr/bin/grep","-nF","literal_pattern","Engine.rs"],"after":[1,2]}
JOBS
```

Check `ready.jobs` for actual capacity. Send one JSON object per line, up to 64 KiB including the newline. Top-level arrays and duplicate fields are rejected. Reassemble `output` by ID, stream and byte offset, decoding `base64` when present. Check every `error` and `done.ok`, even when the runner exits successfully. Use `--logs /trusted/dir --preview 4096` only when authorized to retain full logs.

Drain stdout and stderr while sending requests. Closing stdin drains accepted work. Send `{"op":"cancel","id":3}` to cancel one pending job or kill its running group. A full event pipe delays cancellation. If the reader cannot resume, close the event pipe or send SIGTERM to the runner and wait for exit. Verify unfinished work before retrying. The [reliability tests](../Tools/Jobs/tests/session.rs) cover a stalled reader, interleaved streams, cancellation, malformed requests and 100 queued tasks.

Use `jterm-jobs --jobs 4` for programs, in-process reads or both. The default loads JCore at the first runnable `read`. `ready.jcore` means the runner accepts reads. Check `done.ok` because discovery or loading can still fail. Use `--no-jcore` to disable reads or `--jcore` to require a trusted absolute path at startup. The options conflict.

For [repeated reads](#background-job-throughput), `jterm-jobs` automatically discovers the [trusted JCore installation](../Tools/Jobs/README.md#in-process-reads) at `~/.local/lib/libjcore.dylib`. When `ready.jcore` is true, send `{"op":"read","id":4,"reads":[["head","-n","1","Engine.rs"],["understand","Tools/Jobs/src","dispatch"]]}` to get text plus advisory source context. Check each result and verify references against current files.

#### Many simultaneous readers on macOS

For a host running dozens of private workers that return large source files, try a Unix socket pair for each runner’s event stream. Under heavy pipe use, later workers can spend more time waiting for stdout to drain. Compare with ordinary pipes on your workload first. Small requests may see no benefit.

This Python example takes a trusted argument list and project directory. It creates no listening socket. The host still writes requests to a private stdin pipe. Set both socket buffers before launching the worker. If the system refuses the buffer sizes, use your ordinary pipe setup.

```python
import socket
import subprocess

def start_runner(argv, cwd):
    reader, writer = socket.socketpair()
    with reader, writer:
        # Set receive capacity first. Use only the private output channel.
        reader.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 256 * 1024)
        writer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 256 * 1024)
        events = reader.makefile("rb", buffering=64 * 1024)
        try:
            runner = subprocess.Popen(argv, cwd=cwd, stdin=subprocess.PIPE, stdout=writer)
        except BaseException:
            events.close()
            raise
        return runner, events
```

Read the ready event from `events` and keep draining it while sending approved requests. Check each result by ID. For normal shutdown close `runner.stdin`, drain `events` to EOF, close it and check `runner.wait()`. Keep stderr separate. Each socket needs kernel memory, so measure peak memory and limit the number of workers to the actual workload.

#### Search without line numbers

Use `-N` in place of `-n` when only the matching text matters. This requires a JCore build that supports unnumbered pattern previews.

```json
{"op":"read","id":5,"reads":[["preview","rg","80","-N","tail","5","error|warning","log"]]}
```

To reproduce the size comparison, write 99,999 lines of `healthy` followed by five lines of `warning: slow`, each ending in LF. With `-n`, the five results contain 105 text bytes including the line numbers and colons. With `-N`, they contain 70. All three paired requests returned the expected six results. These counts exclude JSON framing. Check `done.ok` and each status before using the result.

To read several files from one agent, put a `["preview","rg","80","-N","-m","5","if |return",FILE]` entry for each file in one `reads` array. Reuse the session for related work in the same approved project.

On an M3 Ultra, each client asked for the same four source previews five times. The table shows median wall time in milliseconds over 17 randomized rounds. Each cell compares a JUtils `5dbd3e6` batch started by `run` with the matching in-process `read` on JCore with `-N` support. Both used the same universal JTerm runner with one job slot. These numbers measure the choice of read method. They exclude the GUI and model time.

| Time until all clients finish | 1 client | 10 clients | 30 clients |
|---|---:|---:|---:|
| First reply including startup | 7.35 → 5.07 | 24.17 → 20.84 | 74.80 → 61.20 |
| One repeat, median of four | 2.744 → 0.209 | 4.12 → 0.54 | 17.25 → 2.49 |
| Full session including shutdown | 19.00 → 6.44 | 40.88 → 23.82 | 145.82 → 73.33 |

One client's session used 15.59 → 4.47 ms CPU. With the new JUtils CLI the same session took 17.66 ms, and with macOS awk it took 14.97 ms. Each method returned the same first five hits per file, clipped at 80 bytes. Checkouts need `Session.m`, `Engine.rs`, `Terminal.c` and `Renderer.m`. Run this from the JTerm root with the older helpers in `$OLD` and the matching new tools in `$NEW`. Both awk implementations are included when available.

```sh
python3 -I bench/preview.py "$NEW/jterm-jobs" "$OLD/jutils" "$NEW/jutils" "$NEW/libjcore.dylib" --clients 1 10 30 --rounds 17 --seed 301336
```

The runner now writes JCore replies without copying each result into a second JSON tree. With the same JCore on both sides, a single client receiving four 8 KiB reads together took 0.193 → 0.181 ms per warm group. The new runner won 37 of 51 randomized pairs. The median paired reduction was 4.39%. Individual 8 KiB reads and the 10- and 30-client follow-ups showed no consistent timing gain. The benchmark checks every job ID, status and output byte. It sends 25 groups to each runner, reports the first separately and takes the median of the remaining 24.

```sh
python3 -I bench/replies.py "$OLD/jterm-jobs" "$NEW/jterm-jobs" "$NEW/libjcore.dylib" --clients 1 --rounds 51 --seed 301334
python3 -I bench/replies.py "$OLD/jterm-jobs" "$NEW/jterm-jobs" "$NEW/libjcore.dylib" --clients 1 10 30 --rounds 17 --seed 301335
python3 -I bench/replies.py "$OLD/jterm-jobs" "$NEW/jterm-jobs" "$NEW/libjcore.dylib" --clients 10 30 --rounds 43 --seed 301339
```

One runner serves one approved project and permission boundary. Validate every operation before submission. A `run` request can execute arbitrary programs with the caller's access. See the [protocol and limits](../Tools/Jobs/README.md) for scheduling, cancellation and log retention. To opt out, close the session and stop invoking the runner.

### Find a path in colored output

Open a fresh tab with **⌘T** so there are no earlier matches. Run this command to change color between `src/` and `lib.rs`.

```sh
printf 'crates/main/\033[35msrc/\033[36mlib.rs\033[0m:18:pub fn build() {}\n'
```

Press **⌘F**, type `src/LIB.rs` and press **Return**. Find selects `src/lib.rs` across the color change. Use **⌘G** for the next match or **⇧⌘G** for the previous one. **Esc** dismisses the search field.

Find ignores case and searches one display row at a time. If a path wraps, search for the filename and check the surrounding text.

## Agent skill

On a new Mac, follow the [agent setup guide](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md) to install the matching tools and verify JCore, skills and MCP.

The [JTerm skill](../.agents/skills/jterm/SKILL.md) helps Codex and Claude Code choose between an [agent runner](#run-an-agent-without-a-terminal) and a visible session, inspect a specific tab or search scrollback. Use [JBash](https://github.com/JudeMurphy/JBash/blob/main/README.md#for-ai-agents) for scripts and [JUtils](https://github.com/JudeMurphy/JUtils/blob/main/README.md#for-ai-agents) to inspect saved files. The [agent command guide](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-commands.md) covers all three tools.

| Agent | Example prompt |
| --- | --- |
| Codex | `$jterm Open this project in a fresh JTerm window and verify its working directory.` |
| Claude Code | `/jterm Show me how to scroll through a build log while watching new output in the same session.` |

Use [Find](#find-a-path-in-colored-output) to revisit a path you saw in a running session. For a complete file list, search the checkout directly. Older rows can leave scrollback.

Both agents share one skill in this checkout. To adopt it elsewhere, copy the [skill folder](../.agents/skills/jterm) into the project's `.agents/skills/` for Codex or `.claude/skills/` for Claude Code. For both, keep the Codex copy and the relative link `.claude/skills/jterm` → `../../.agents/skills/jterm`. Install JTerm separately. Remove the project skill entries to opt out.

### Inspect source with JBash and JUtils

To inspect the Rust code behind Find, run this from the JTerm checkout. Set the paths to your [JBash](https://github.com/JudeMurphy/JBash) and [JUtils](https://github.com/JudeMurphy/JUtils) builds. JBash starts one command and leaves your login shell unchanged.

```sh
JBASH=/path/to/JBash/target/universal/jbash
JUTILS=/path/to/JUtils/dist/jutils
"$JBASH" -c 'LC_ALL=C "$1" pipe nl -ba "$2" :: sed -n 267,280p' inspect "$JUTILS" Engine.rs
```

JUtils prints the excerpt with its original line numbers. Look for `literal_pattern` in [Engine.rs](../Engine.rs).

## Performance

**Apple M4 MacBook Air** · 10 cores · 24 GiB · macOS 26.6.2 · December 25, 2026

These measurements use the ARM64 slices of the universal builds. Interactive results use the median of four sessions per workload.

### Terminal output and response

JTerm processed **401,408 lines in 203.70 ms** across 21 bursts of plain text, colored output and UTF-8 on a 104 × 29 grid. Each burst starts at the first write to the pseudo-terminal (PTY) and ends at the cursor reply. Timing excludes shell commands and display latency.

The [throughput comparison](images/compare.svg) pairs [JTerm’s current runs](../Benchmarks/pty-current.csv) with [earlier runs of the other terminals](../Benchmarks/earlier-terminals.csv) on the same M4. Each app received the same output on the same grid. JTerm’s individual times ranged from 145.82 to 271.06 ms. Apple Terminal’s single session is a reference. The other figures use four-session medians. [Test conditions](../Verification.md#test-conditions).

| Workload | Result |
| --- | ---: |
| PTY throughput for 24.5 MiB | **120.3 MiB/s** |
| Idle cursor reply | 47.17 µs |
| Idle cursor reply, p95 | 85.92 µs |
| Terminal CPU during burst test | 381.94 ms |
| Peak terminal memory footprint | 122.39 MiB |
| Parse the same 24.5 MiB in memory | 22.27 ms |

![Rio 44.58 µs median, 85.00 µs p95. Ghostty 44.75 µs median, 88.98 µs p95. JTerm 47.17 µs median, 85.92 µs p95. Apple Terminal 137.63 µs median, 148.38 µs p95. kitty 237.48 µs median, 3540.52 µs p95. 101 probes per session. Four sessions per app except one for Apple Terminal.](images/detail.svg)

Each session measured 101 idle cursor replies. Each p95 value is the median of the available session percentiles. CPU time includes warm-ups and drawing. Memory is the peak physical footprint over the session. The in-memory test measures the parser alone.

### Full scrollback

When history fills, JTerm appends short lines to 4 KiB pages and reuses a page once its last row leaves history. A short, single-style line can store just its printed cells and pen. A row with other characters than ASCII takes two bytes for each printed column, or four with emoji, plus its pens. Find and text export still see the full width. A full-screen scroll usually advances the row index by one slot. Single-byte writes skip the large batch scanner.

On December 29, 2026, we ran 81 randomized rounds on an M3 Ultra with macOS 27.0.1. Each entry is the median time in milliseconds for the entire workload. The last ten rows each measure 8,192 writes. Each parser starts a fresh 104 × 29 terminal with a requested history of 4,096 lines. Actual storage can differ between engines. Full-history tests warm up with 4,200 lines. Other tests use 32 writes. The last test alternates 1 + 93 and 60 + 34 characters per pair of lines after each 4,096 lines.

[Parser.c](../Benchmarks/Parser.c) times in-memory writes only. The [driver](../Benchmarks/rows.py) discards the first round, checks each write size and count, and compares visible text and cursor position before and after every timed loop. It normalizes empty cells and wide-character continuation cells to spaces. `make test` separately checks attributes, history and rendering. These measurements exclude PTY delivery, drawing and startup.

| Input | JTerm `c201aee` | Ghostty VT 1.1.0 | JTerm with paged history | Wins vs prior | Wins vs Ghostty |
| --- | ---: | ---: | ---: | ---: | ---: |
| 8 MiB plain logs | 2.516 | 4.616 | 1.655 | 81 | 81 |
| 4 MiB colored logs | 2.273 | 10.240 | 1.833 | 81 | 81 |
| 4 MiB UTF-8 logs | 3.410 | 8.999 | 3.015 | 81 | 81 |
| 4 MiB wrapping text | 0.617 | 1.815 | 0.511 | 80 | 81 |
| 4 MiB scrolling inside a region | 0.573 | 2.592 | 0.380 | 80 | 81 |
| 32,768 progress edits | 1.207 | 2.030 | 0.991 | 81 | 81 |
| 1,024 repaints | 0.729 | 1.306 | 0.587 | 81 | 81 |
| 62 characters + CRLF, starting with 32 warm-up writes | 0.502 | 0.584 | 0.287 | 81 | 81 |
| 1 character + CRLF, full history | 0.379 | 0.288 | 0.259 | 81 | 76 |
| 62 characters + CRLF, full history | 0.451 | 0.417 | 0.283 | 81 | 81 |
| 1 character with CR and erase to end of line | 0.289 | 0.531 | 0.226 | 81 | 81 |
| 1 byte at a time | 0.140 | 0.114 | 0.113 | 80 | 45 |
| CR + 1 character | 0.170 | 0.136 | 0.111 | 81 | 81 |
| 3 characters + CRLF, full history | 0.440 | 0.312 | 0.281 | 81 | 78 |
| 32 characters + CRLF, full history | 0.408 | 0.329 | 0.283 | 81 | 80 |
| 3 colored characters + reset and CRLF, full history | 0.674 | 0.611 | 0.562 | 81 | 80 |
| Two lines of changing length, full history | 0.847 | 0.653 | 0.563 | 81 | 81 |

Peak process RSS across the full suite fell from 5.33 to 3.91 MiB, compared with 6.75 MiB for Ghostty. The single-byte result was a tie on ARM64. Under Rosetta, Ghostty handled 8,192 single-byte writes in 0.156 ms and JTerm in 0.178 ms. For a carriage return followed by one character, Ghostty took 0.171 ms and JTerm 0.177 ms. In the other 15 workloads JTerm had the lower median of 51 x86-64 rounds. We have no timings from a physical Intel Mac.

Build the same harness on both revisions. For the optional third parser, set `gh` to the macOS slice of the [Ghostty VT 1.1.0 static library](https://release.files.ghostty.org/libghostty-vt/1.1.0/ghostty-vt-1.1.0.xcframework.zip).

```sh
prior=$(mktemp -d)
git archive -o "$prior/base.tar" c201aee
tar -xf "$prior/base.tar" -C "$prior"
cp Benchmarks/Parser.c Benchmarks/Grid.m "$prior/Benchmarks/"
make -j3 -C "$prior" .build/parser .build/render/grid
make -j3 .build/parser .build/render/grid
python3 -I Benchmarks/rows.py "$prior/.build/parser" .build/parser --rounds 81 --seed 292176

gh=/path/to/ghostty-vt.xcframework/macos-arm64_x86_64
/usr/bin/clang -arch arm64 -arch x86_64 -O3 -flto -Wl,-dead_strip -fstack-protector-strong -DGHOSTTY \
    -I"$gh/Headers" Benchmarks/Parser.c "$gh/libghostty-vt.a" -o "$prior/ghostty-parser"
python3 -I Benchmarks/rows.py "$prior/.build/parser" .build/parser --ghostty "$prior/ghostty-parser" --rounds 81 --seed 292176
```

For the x86-64 run, extract each binary with `lipo INPUT -thin x86_64 -output OUTPUT` and sign it with `codesign -s - -f OUTPUT`. Use the three extracted paths, `--rounds 51` and `--seed 292177`.

### Compact ASCII rows

JTerm keeps printable ASCII and up to 64 completed style runs in the space already reserved for a row, as far as they fit. Gaps from tabs and cursor moves stay in that form, too. A row with other single characters, such as box lines, check marks or emoji, takes four bytes for each column there instead of one. JTerm can copy that representation into history. For a uniform row, the renderer looks up cached glyphs directly. Operations that need separate cells expand the row backwards to avoid overwriting unread bytes. This applies to the first 128 physical rows at widths from 3 to 512 columns. Concealed characters, characters with combining marks, complex edits and extra styles use the cell path.

The [first compact row experiment](https://github.com/JudeMurphy/JTerm/blob/c201aee/docs/guide.md#compact-ascii-rows) compared `8d04494` with `c201aee` using the earlier 11-case driver. The linked revision includes its build commands, raw workload definitions and results.

### Offscreen grid preparation

Tabs with the same font and size share one set of drawn glyphs, so a new tab starts with the characters of the others. With 30 tabs of 164 × 48, each further tab took 0.06 ms instead of 0.78 ms to prepare its first frame and used 0.9 MiB instead of 1.9 MiB. JTerm remembers which rows are already in each of its three Metal buffers. For unchanged live text it checks row stamps up to the cursor or after it. In history, an unchanged viewport can reuse the whole saved portion. A shifted viewport can copy the overlapping rows. Changes to the palette, atlas, history or screen invalidate the corresponding entries. For a new page, the renderer can use text and color data directly from a uniform ASCII line. Other rows still use individual cells.

[Grid.m](../Benchmarks/Grid.m) requests a drawable but never presents one. Each measurement includes preparing the grid on the CPU. It excludes GPU drawing, display latency and keystroke delivery. The edit, incoming scroll and repaint cases also include parsing. The four history tests start from previously saved output. Moving one line traverses history in both directions. Half-page and full-page tests alternate between two views. A full-page jump shares no rows with the preceding frame.

The table gives the median of 31 per-process means in microseconds per frame on the same M3 Ultra. Each process warms up with four draws per case, then draws `max(1, floor(400 × 4096 / (rows × columns)))` frames. The [earlier results](https://github.com/JudeMurphy/JTerm/blob/c201aee/docs/guide.md#offscreen-grid-preparation) used 30 cases and omitted history movement.

| 164 × 48 grid | `c201aee` | With history reuse | Pairs faster |
| --- | ---: | ---: | ---: |
| Empty | 0.202 | 0.144 | 30 |
| Short log lines | 0.208 | 0.140 | 30 |
| Full rows | 0.232 | 0.170 | 29 |
| Colored log lines | 0.466 | 0.403 | 28 |
| Unicode | 0.316 | 0.244 | 31 |
| Unchanged history | 62.844 | 0.056 | 31 |
| Text selected | 4.036 | 0.717 | 31 |
| Edit one line | 0.249 | 0.177 | 30 |
| Incoming output scrolls one line | 2.536 | 2.434 | 22 |
| Repaint every line | 6.430 | 6.276 | 24 |
| Move one line through history | 64.886 | 2.161 | 31 |
| Jump half a page | 63.480 | 2.797 | 31 |
| Jump a full page | 62.636 | 3.516 | 31 |

For 240 × 92, an unchanged history view went from 175.067 to 0.056 µs. Moving through that history one line at a time went from 175.940 to 5.521 µs. Under Rosetta, 25 pairs on the 164 × 48 grid gave 94.734 → 3.565 µs per one-line history step. A later change to compact rows made both history cases [a few percent slower](../bench/results.md#rows-with-tabs-colors-and-emoji).

The [driver](../Benchmarks/grid.py) checks all 39 workloads per process and uses `jterm-jobs` at 10 and 30 processes. Group times include launch and exit. Peak RSS is the median per process within each group and then across groups.

| Processes | Group elapsed, ms | Peak RSS, MiB | Faster groups |
| ---: | ---: | ---: | ---: |
| 1 | 223.95 → 89.94 | 34.53 → 32.97 | 31/31 |
| 10 | 442.43 → 198.31 | 35.36 → 33.91 | 31/31 |
| 30 | 841.53 → 426.10 | 36.10 → 34.32 | 31/31 |

The 240 × 92 live scroll was slower within the full suite at 10 processes (5.91 → 7.42 µs) and 30 processes (5.63 → 6.58 µs). In a separate run of just that case, with 5,600 repetitions scaled by area and 23 randomized pairs, the 30-process result was 14.68 → 14.32 µs with 15 wins. Treat live scrolling under load as unresolved.

Use the [build steps above](#full-scrollback) on a Mac with Metal and `jterm-jobs` on PATH. No window opens.

```sh
for n in 1 10 30; do
    python3 -I Benchmarks/grid.py "$prior/.build/render/grid" .build/render/grid --clients "$n" --rounds 31 --repeats 400 --seed "$((292135+n))"
done
```

For the Rosetta run, extract and sign the x86-64 builds as above, keep `Grid.metal` next to each executable and use `--clients 1 --rounds 25 --repeats 400 --seed 292178`.

### Agent launch costs

The [Rust runner](../Benchmarks/agent.rs) timed the same commands through five launch routes. The system tools came from macOS 26.6.2 (25G83), including Zsh 5.9 and Bash 3.2.57 as `/bin/sh`. The [results](../Benchmarks/agent.csv) include all widths, latency, CPU time, utilization and peak RSS. Values here are completed commands per second. Higher is better.

<details>
<summary><strong>Compare all five launch routes at 1, 8, 16 and 30 jobs</strong></summary>

| Task | Jobs | Direct | jterm-exec | macOS env | Zsh | macOS script |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Launch true | 1 | 1041.2 | 438.5 | 518.9 | 280.5 | 362.9 |
| Launch true | 8 | 1873.4 | 1085.4 | 1453.7 | 930.3 | 75.5 |
| Launch true | 16 | 3524.4 | 1834.7 | 1951.1 | 1425.5 | — |
| Launch true | 30 | 3718.3 | 2317.1 | 2561.7 | 1694.3 | — |
| Inspect source | 1 | 183.7 | 153.7 | 159.2 | 139.6 | 143.2 |
| Inspect source | 8 | 716.8 | 596.6 | 608.3 | 552.9 | 128.4 |
| Inspect source | 16 | 640.4 | 610.4 | 638.8 | 574.6 | — |
| Inspect source | 30 | 820.8 | 695.3 | 722.7 | 640.7 | — |
| Read 960 KiB | 1 | 894.2 | 446.7 | 511.4 | 295.0 | 123.4 |
| Read 960 KiB | 8 | 3267.7 | 1839.4 | 2005.7 | 1302.4 | 113.4 |
| Read 960 KiB | 16 | 3371.5 | 1813.3 | 2195.5 | 1504.2 | — |
| Read 960 KiB | 30 | 3615.4 | 2137.7 | 2401.2 | 1642.0 | — |

</details>

Direct execution was fastest throughout. On the 960 KiB stream, `jterm-exec` delivered **3.62× the throughput** of the PTY route at one job. At 30 jobs it reached **1.30× the throughput** of the Zsh wrapper, with **15.55 ms** p95 latency. The system `env` wrapper was faster. macOS `script` failed to open PTYs at 16 and 30 jobs on this Mac. The dashes omit those entire runs, including any successful launches.

```sh
make -j4 agent .build/agent-bench
.build/agent-bench > .build/agent.csv
```

The driver runs `/usr/bin/true`, a shell script that checks `Engine.rs` and extracts one function signature with grep and sed, and `/bin/cat` on 32,768 colored progress records. Carriage returns keep the bytes identical through the PTY. The alternatives invoke the program directly, through `/usr/bin/env`, with `/bin/zsh -f -c 'exec "$@"' runner` or via `/usr/bin/script -q /dev/null`. Only `script` creates a PTY. No route opens a GUI.

After one warm-up per route and width, the driver rotates launch order for 25 batches at one job and 10 at higher widths. System caches stay warm. Each batch spans the first launch through the last child’s exit and stdout collection. Every sample must return success and identical bytes. Rates divide completions by total batch wall time. p95 uses nearest rank. The driver uses `wait4` for CPU and peak resident memory of individual children. Busy cores divide charged CPU seconds by wall seconds. This excludes the driver’s own CPU time.

### Simultaneous first reads

Run [first_read.py](../bench/first_read.py) with two signed universal helpers, an eligible account and an installed JCore matching the running architecture. The first executable is from `943bb08`. Each session starts in a temporary directory. The driver waits for all runners to report ready, sends one `head -n 1` request per session and checks every job ID, status, byte and exit. The clock starts at the first request and stops at the last reply. It includes library discovery and loading but excludes runner startup and shutdown.

```sh
python3 -I bench/first_read.py /path/old-jobs /path/new-jobs --rounds 100 --seed 291836
```

M3 Ultra, macOS 27.0.1, JUtils `3f75621`. Each round ran both versions in random order. Failures count individual sessions reporting `JCore disabled`. Medians include only rounds where both versions completed every request.

| Concurrent sessions | Reads per version | Failures before → after | Complete pairs | Median group ms before → after |
|---:|---:|---:|---:|---:|
| 1 | 100 | 0 → 0 | 100 | 1.96 → 1.98 |
| 10 | 1,000 | 2 → 0 | 98 | 3.65 → 3.68 |
| 30 | 3,000 | 9 → 0 | 91 | 7.34 → 7.31 |

This measures reliability during concurrent first reads. The timing differences are small. Reuse a session for repeated reads. With an approved MCP connection, send independent reads in one `jutils_read` call. Do not replay a batch containing programs when a read fails.

### Background job throughput

![JTerm at 100 requests. 8.70× vs macOS head. Runner + JCore 48,612 per second, macOS head 5,584 per second, Runner + head 5,263 per second.](images/scale.svg)

Each request read the first line of `Engine.rs` on the M4 above. **JCore handled 5.45× as many reads per second** as fresh macOS `/usr/bin/head -n 1 Engine.rs` processes at width 30. Launching the same program through the event runner cost throughput at every width. Prefer a direct launch for a single command.

| Requests per wave | Direct head/s | Runner + head/s | Runner + JCore/s | JCore vs direct | JCore warm wave p95 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1,123 | 1,030 | 8,737 | 7.78× | 0.039 ms |
| 8 | 4,322 | 3,287 | 11,951 | 2.77× | 0.157 ms |
| 16 | 4,882 | 4,146 | 19,726 | 4.04× | 0.273 ms |
| 30 | 5,387 | 4,451 | 29,384 | 5.45× | 0.445 ms |
| 100 | 5,584 | 5,263 | 48,612 | 8.70× | 1.447 ms |

The [Rust benchmark](../Tools/Jobs/examples/jobs.rs) rotated the three routes across six batches per width. Each batch issued 24 waves at width 1 and four waves otherwise. Direct launches used prepared worker threads. Each runner batch included startup and shutdown. JCore serviced requests serially in one session. The driver checked every status and byte. [Raw results](../Benchmarks/jobs.csv) include first and warm wave latencies, CPU milliseconds per request, average cores and peak RSS in MiB. Darwin `wait4` records usage for each direct child or runner. Peak RSS is the largest value reported for one child. Driver CPU and memory are excluded. The first request at width 1 took 1.857 ms with JCore versus 0.897 ms directly at the median. Filesystem caches stayed warm. These figures measure repeated reads only. Builds, terminal rendering and model time are outside this test.

To reproduce on a host with the trusted [JUtils](https://github.com/JudeMurphy/JUtils) library installed, run from this checkout.

```sh
make jobs
cargo build --locked --release --manifest-path Tools/Jobs/Cargo.toml --target-dir .build/jobs --example jobs
.build/jobs/release/examples/jobs
```

### Search and scrollback

Each test feeds 5,120 rows into a 29-row terminal with 4,096 saved rows. Find searches the retained history and the visible screen. Single searches find a match on the last row. The navigation test visits eight failures in the mixed log, then steps backward eight times. The build logs list numbered packages and versions. In the second build log, each package name contains `ro` and all the letters in `error`. The mixed log combines plain, colored and multilingual text.

<details>
<summary><strong>Inspect search and navigation timings</strong></summary>

| Operation at 104 columns | First call | Repeat |
| --- | ---: | ---: |
| Find `error` in a build log | 0.078 ms | — |
| Find `error` in a build log with many near matches | 0.092 ms | — |
| Find `error` after multilingual tests | 0.578 ms | — |
| Find `src/lib.rs` in colored search results | 0.095 ms | — |
| Find `src/lib.rs` in plain search results | 0.097 ms | — |
| Find `test failed` in a colored log | 0.082 ms | — |
| Find `❌` after colored ASCII test output | 78.75 µs | — |
| Find `❌` after multilingual test output | 80.20 µs | — |
| Find `❌`, `⚠`, `🛑` and `🚨` in the multilingual log, total | 254.65 µs | — |
| Find `needle` in a mixed log | 0.267 ms | 75.50 ns |
| Walk eight hits forward and back in a mixed log | 0.286 ms | 0.656 µs |
| Read colored log history | 0.344 ms | — |
| Read the colored log after Select All | 0.325 ms | 9.63 µs |
| Read a colored emoji log after Select All | 0.353 ms | 9.15 µs |
| Read mixed log history after Find, unchanged on repeat | 0.413 ms | 16.00 ns |
| Read the visible screen, unchanged on repeat | 7.67 µs | 22.00 ns |
| Read the visible screen, edited on repeat | 7.40 µs | 2.70 µs |
| Read a 1,024-row selection, unchanged on repeat | 0.114 ms | 16.25 ns |
| Read a log with decomposed accents after Select All | 0.393 ms | 8.85 µs |

</details>

| Select All workload | Parse input | First read | Repeat read |
| --- | ---: | ---: | ---: |
| 104 columns · RGB · 64 bytes per row | 0.513 ms | 0.315 ms | 6.70 µs |
| 104 columns · RGB · 128 bytes per row | 0.543 ms | 0.526 ms | 14.13 µs |
| 320 columns · green PASS · 64 bytes per row | 0.737 ms | 0.435 ms | 12.38 µs |
| 640 columns · green PASS · 64 bytes per row | 1.118 ms | 0.657 ms | 16.03 µs |

Find can skip saved rows without decoding them. If you then read the full history, JTerm decodes those rows on demand. [Finding `needle` and reading the mixed log](../Verification.md#searching-similar-strings-and-reading-wide-rows) took **0.675 ms** together, using the median of the combined time in each run.

The edited screen and Select All tests add one character before each repeat. Unchanged screen, selection and mixed history reads use ten batches of 32 calls. The repeated `needle` search uses the same batching, clearing the selection each time. Other repeats use ten runs. These timings measure in-process work and exclude drawing, AppleScript transport, clipboard transfers, file I/O and printing. A dash marks an unmeasured case.

[Terminal data](../Benchmarks/pty-current.csv) · [Parser and scrollback data](../Benchmarks/fragments.csv) (`universal` rows) · [Reproduce the benchmarks](#reproduce-the-benchmarks)

### Time a path search

From the checkout, run the [scrollback test](../Benchmarks/Scrollback.m) without opening a window.

```sh
make .build/scrollback
.build/scrollback --paths
.build/scrollback --files
```

Each `scrollback` run prints the time for the first search in **milliseconds**. The table reports the median of four runs. Both modes feed 5,120 near matches containing `src/lib_test.rs`, then a single plain `crates/main/src/lib.rs:18:pub fn build() {}` line. The test searches for `src/LIB.rs` and checks that Find selected exactly `src/lib.rs`.

`--paths` colors the preceding results. `--files` leaves them plain. The [interactive example](#find-a-path-in-colored-output) puts a color change inside the match itself.

## Why JTerm is fast

JTerm reads the next chunk of shell output while it parses the current one. Rust scans 16 bytes at a time with NEON on Apple Silicon and SSE2 on Intel. When a build log scrolls by, JTerm can store entire lines as text and wait to decode them until you need them for scrolling, search or resizing.

Rust checks up to 16 possible starting positions at once in saved text. For printable ASCII queries of 4 to 64 bytes without spaces, Find first looks for a four-byte fragment toward the end of the query. For example, `lib.` helps distinguish `src/lib.rs` from `src/lib_test.rs`. A color change inside the fragment keeps the row eligible. The Shift-And algorithm checks the full query across style changes. On multilingual rows, the filter preserves potential case-folded matches such as `ß` and `ss` for Foundation.

For queries beginning with a symbol such as `❌`, Rust can rule out a row if it lacks a required UTF-8 byte. For kana, Han and Hangul, it only skips ASCII rows so equivalent spellings remain eligible. Foundation confirms each new match. Each pane remembers up to 32 successful search steps for the current query, starting selection and direction. New input, a reset, a resize or any change in saved rows clears those steps.

Rust copies printable spans directly to UTF-16 and skips validated style codes when reading saved text. It can preserve a single combining accent after an ASCII base, as in decomposed file names. Rows that may conceal text or require complex glyph handling go through libvterm.

Text after a full reset of its style, as `tput sgr0` sends it with a character set change, takes the same fast path as plain text. In the engine alone a sample of plain text went from 12.2 to 0.62 ms and a sample of code from 20 to 6.6 ms. This was not measured in a window.

A wide terminal can contain thousands of short lines. JTerm estimates their combined size from the saved bytes before allocating padded row copies. It checks the actual text length before retaining it.

Each pane can reuse an immutable copy of its last multi-row selection or visible screen. A different range, new input, a reset, a resize or a change to scrollback forces a fresh read. The saved history prefix, full snapshot and partial range share a limit of 1,048,576 UTF-16 units per pane, in addition to the 1 KiB per-row limit. [Metal draws the visible grid in one call](#inside-jterm).

## Working in JTerm

[Keyboard shortcuts](#shortcuts) · [AppleScript](#applescript) · [How JTerm works](#why-jterm-is-fast)

### Read two parts of one log

Press **⌘D** to open a second view of the same shell. Scroll back in the upper pane while the lower pane follows new output. Both views share one process and have independent scroll positions. Press **⇧⌘D** to close the upper pane or **⌘T** for an independent shell.

1. Before a long build, press **⌘U** to mark the current row. Jump between marks with **⌘[** and **⌘]**.
2. Press **⌘F**, type `error` and press **Return**. Use **⌘G** for the next match or **⇧⌘G** for the previous one. Find ignores case and searches one display row at a time.
3. Select the relevant output and press **⌘S** to save it as UTF-8. With no selection, JTerm exports all available text.

### Bring a project back tomorrow

1. Open a tab for each directory you use. New tabs and windows inherit the active shell’s directory by default. A missing directory falls back to your home folder.
2. Give tabs descriptive titles with **⇧⌘I**, then choose **Window Groups → Save Window Group…**. Selecting the group later opens it alongside your current windows.
3. For automatic restoration, leave the windows open and quit with **⌘Q**. JTerm remembers window positions, tabs, active selections, splits, titles, directories, profiles and font sizes. Closing the last window clears the automatic layout.

**Restoration starts fresh shells.** JTerm cannot resume running processes, SSH connections or environment changes. It never replays commands from a saved layout. Save work before quitting. The close warning checks foreground jobs and can miss background work.

### Make the terminal yours

Choose **Graphite** or **Paper** from **Profiles**. Open **Settings** with **⌘,** to edit the font, text, background, cursor and selection colors. Save under a new name to create a default profile. The **Profiles** menu imports and exports these appearance settings in Apple Terminal’s `.terminal` format. JTerm ignores embedded startup commands.

Settings also control directory inheritance, Option as Meta, audible and visual bells, and automatic restoration. New sessions keep up to **4,096 rows** of scrollback by default. Set the limit to zero to disable history for new sessions.

### Connect and move text

Choose **Shell → New Remote Connection…** and enter a destination such as `user@host` or an SSH config alias. JTerm opens a new shell and runs `ssh` with that destination. For custom flags, use the shell directly.

Drag files from Finder to insert shell-quoted paths. Text with line breaks is pasted without a question. Programs that enable bracketed paste, such as zsh, show it and wait for Return. Others, such as the Bash of macOS, run each line at once. Hold **Shift** while selecting text in a program that captures the mouse.

## Shortcuts

| Action | Keys |
| --- | --- |
| New window · New tab · Close | ⌘N · ⌘T · ⌘W |
| Next tab · Previous tab · Jump to tab | ⌃Tab · ⌃⇧Tab · ⌘1 through ⌘9 |
| Split view · Close split | ⌘D · ⇧⌘D |
| New command · SSH connection | ⇧⌘N · ⇧⌘K |
| Inspect session · Edit title | ⌘I · ⇧⌘I |
| Find · Next match · Previous match | ⌘F · ⌘G · ⇧⌘G |
| Add mark · Previous mark · Next mark | ⌘U · ⌘[ · ⌘] |
| Oldest output · Live prompt | ⌘Home · ⌘End |
| Scroll one row | ⌥⌘Page Up or ⌥⌘Page Down |
| Scroll by page · Clear scrollback | ⌘Page Up or ⌘Page Down · ⌘K |
| Select all · Copy · Paste | ⌘A · ⌘C · ⌘V |
| Select a word · Select a row | Double-click · Triple-click |
| Export text · Print | ⌘S · ⌘P |
| Larger text · Smaller text · Reset size | ⌘= or ⌘+ · ⌘− · ⌘0 |
| Move by word · Interrupt · Send EOF | ⌥← or ⌥→ · ⌃C · ⌃D |
| Settings · Quit | ⌘, · ⌘Q |

## AppleScript

Open a project from Script Editor with a folder picker. This script starts a new shell, changes directories, names the tab and returns its terminal device. AppleScript quotes the path so spaces and apostrophes survive the trip to the shell.

```applescript
set projectPath to POSIX path of (choose folder with prompt "Open a project in JTerm")
tell application "JTerm"
    activate
    set projectTab to do script ("cd -- " & quoted form of projectPath & " && pwd")
    set custom title of projectTab to "Project"
    return tty of projectTab
end tell
```

The [scripting dictionary](../JTerm.sdef) exposes windows, tabs, the selected tab, titles, working directories, busy state, visible text and history. Use **⌘I** to check the foreground process. Reading `processes` through AppleScript can return error −10000. `do script` returns a tab reference immediately. The command may still be running.

With an explicit target, `do script "pwd" in front window` sends text and Return to the selected tab’s foreground program. Only grant automation access to apps you trust.

## Inside JTerm

**One GPU pass draws the entire terminal grid.** The [Metal shader](../Grid.metal) maps each pixel to a cell, looks up the glyph in a texture and combines it with the cell’s colors, decorations and cursor. That takes one compute pass per view update, regardless of the number of visible characters. A compute pass also makes the graphics driver reserve about 150 MiB less than a render pass did on an M3 Ultra.

Follow a line of output from the shell to the screen.

| Stage | Implementation |
| --- | --- |
| [Read from the shell](../Session.m) | Two serial queues read the PTYs. A worker handles continuing streams and blocking refills on busy queues so a new tab can respond immediately. At most two readers wait for more data. Idle tabs hold no extra wait descriptors. Each tab can have four chunks queued and one in flight. Only that reader pauses when its slots fill. |
| [Scan printable text](../Engine.rs) | Rust checks 16 bytes at once and stops at control bytes, DEL or non-ASCII input. Rust also identifies complete, independent rows for deferred decoding and converts plain history rows directly to UTF-16. |
| [Update the screen](../vendor/src/screen.c) | Eligible ASCII runs share a style and one damage rectangle. A full-screen upward scroll on the primary screen advances a row index, avoiding a copy of every visible row. |
| [Keep history](../Terminal.c) | During bulk output, self-contained rows that scroll past the screen within a single batch can stay encoded until a search, resize or scroll needs them. A long line becomes one saved row for each screen row when it wraps in unstyled text. Cursor motion, styled text over a row end and complex control sequences use the regular parser. |
| [Render the view](../Renderer.m) | Core Text rasterizes glyphs on demand into a Metal texture. Windows share a pipeline and command queue. The renderer rotates through three grid buffer slots and checks GPU completion before reuse. |

## Reproduce the benchmarks

Open a fresh JTerm window, change to the checkout and resize until `stty size` prints `29 104`. Keep the window in front and avoid typing or resizing until the summary appears. **The throughput test fills scrollback and clears the display.**

```sh
make .build/throughput .build/parser .build/scrollback
.build/throughput .build
.build/parser
.build/scrollback
for mode in build paths files progress status marker symbols changes navigate color search selection emoji decomposed viewport live section rgb styled wide ultrawide; do
  .build/scrollback "--$mode"
done
```

Use four fresh sessions in total. [Throughput](../Throughput.c) saves a uniquely named CSV in `.build/`. For each session, sum `elapsed_ms` for rows with `bytes > 0` and `run > 0` to exclude warm-ups. Divide 24.5 MiB by the median session total in seconds for throughput.

The [parser](../Benchmarks/Parser.c) prints its total in milliseconds. The [scrollback test](../Benchmarks/Scrollback.m) reports Find and history times in milliseconds. The RGB, styled and wide modes print parsing time, then the first read and ten repeat reads.

For an automated PTY run, use `make all .build/throughput .build/compare` followed by `.build/compare .build --pty`. The [Rust driver](../Benchmarks/compare.rs) opens a temporary copy of JTerm with isolated shell startup files. Its CSV row contains total burst time, median cursor reply, p95 cursor reply, CPU time (all in milliseconds) and peak footprint in bytes. Missing process statistics stay blank.

To compare terminals, repeat the same probe at the same grid size in each app. Divide the other app’s elapsed time by JTerm’s for the same payload, using unrounded session medians where available.

When refreshing results, replace the headline, chart and tables together. Show only the final measurements for the current JTerm build.

## Reliability and limits

| Command | Coverage |
| --- | --- |
| `bash Tests/Build.sh` | Clean parallel build, signed app replacement and preservation of the existing bundle on packaging failure |
| `make test` | Optimized and reference parsers, offscreen colors, cursor, erased cells, UTF-8, alternate screen, history, resizing and benchmark calculations |
| `make test-agent` | Launcher arguments, binary streams, working directory, environment, closed input, signals, status, launch errors and 32 concurrent clients |
| `make test-jobs` | Background queues, cancellation, stream ordering, binary logs, malformed requests, disconnects, dependencies and 100 queued tasks |
| `make sanitize` | AddressSanitizer and UndefinedBehaviorSanitizer across 100 engine lifecycles, 100,000 fragmented inputs and 7,700 resizes |
| `make check-permissions` | Offscreen setup sheet, choice routing and launch preferences without requesting any permissions |
| `make check-app` | Permission setup, temporary AppKit windows, inline Find, real shells, AppleScript, profiles, tabs, splits and restoration, with user shell startup files disabled |
| `bash Tests/Leaks.sh` | Standalone engine, change in leaks over 30 window lifecycles and a full test-process scan |

The universal build reported **zero leaked bytes** at engine exit, across 30 window lifecycles and in the full test process with Apple Development signing. Ad hoc builds can still trigger App Intents connection leaks on macOS 26.6.2. See the [leak reports](../Verification.md#leak-retest) for the scope of these results.

The [launcher tests](../Tests/Exec.rs) include an optional integration check. After `make test-agent`, set `JBASH` and `JUTILS_AGENT` to absolute paths of trusted builds, then run `JBASH="$JBASH" JUTILS_AGENT="$JUTILS_AGENT" .build/exec-test --ignored` to check two round trips through one process.

The [engine tests](../Tests.c) compare batched and ordinary parsing cell by cell, including blank lines, cursor controls and repeated characters. The [app test](../Tests/AppTests.m) checks Find across styled text, wide characters and combining marks, verifies concealed text stays hidden, and checks the last 3,193 lines of an 8,192-line shell burst in order.

JTerm 0.2 implements a subset of Apple Terminal’s features. The split has a fixed midpoint. Older scrollback retains its original column widths. Complex emoji, input methods, accessibility, keyboard mapping and scripting compatibility have known limits.

## Privacy and storage

Window titles and working directories can persist in local preferences. **Saving terminal text is off by default.** If you enable **Keep plain text on disk**, automatic restoration can save the last 65,536 UTF-16 code units per normal-screen tab, including any secrets printed there. Turning it off removes the saved automatic layout. Named window groups never save terminal text.

The bundled parser has no clipboard access. JTerm 0.2 has no automatic updater and has not undergone an independent security audit.

## Acknowledgments

JTerm includes a modified copy of Paul Evans’s [libvterm 0.3.3](https://launchpad.net/libvterm/trunk/v0.3/+download/libvterm-0.3.3.tar.gz) under its [MIT license](../vendor/LICENSE). Local changes cover ASCII runs, scrolling, history storage, control sequence limits and decoder boundaries.

Upstream archive SHA-256

`09156f43dd2128bd347cbeebe50d9a571d32c64e0cf18d211197946aff7226e0`

---

<p align="center">
  <a href="https://github.com/JudeMurphy">Jude Murphy</a> &nbsp; / &nbsp;
  <strong>JTerm</strong> ·
  <a href="https://github.com/JudeMurphy/JBash">JBash</a> ·
  <a href="https://github.com/JudeMurphy/JUtils">JUtils</a>
</p>

## Uncapped job output

`run` and `sh` wait for exit status before printing the heading. Reports of 64 KiB or more now write the captured body directly after the heading. Keep the default cap for large or untrusted output. Use a JSON session for streaming.

Run `python3 -I Benchmarks/jobs-output.py BEFORE AFTER 281223 31` with two universal release helpers. BEFORE was 2c4035f. On an M3 Ultra running macOS 27, each round randomized four routes to print one cached file to /dev/null. An untimed check captured each route's bytes first. The direct and macOS Bash controls send cat output straight to the sink. JTerm also reads the pipe, reports the status and keeps output ordered.

For 16 MiB at 1, 10 and 30 fresh clients, the candidate won 30, 31 and 30 of 31 rounds respectively. Only the first two cleared 5%. One-client median CPU including the child fell from 8.33 to 7.50 ms. RSS is the median of within-round median peak RSS per client, not total RAM. These numbers exclude the terminal window, rendering, JSON sessions and MCP.
