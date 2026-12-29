![JTerm, a terminal for macOS by Jude Murphy](docs/images/jterm.jpg)

**A native macOS terminal that finishes 401,408 lines of output in 0.20 seconds.** Rust reads the output, Metal draws the whole grid in one call. While it waits for you, it uses the least memory of the terminals we tested.

## How it compares

The same 24.5 MiB of plain text, colors and UTF-8, on the same M4 MacBook Air.

| Terminal | Time (ms) | Speed (MiB/s) | vs JTerm |
|---|---:|---:|---:|
| **JTerm** | **204** | **120** | **Fastest** |
| Rio | 274 | 89 | 1.3× slower |
| Ghostty | 278 | 88 | 1.4× slower |
| kitty | 460 | 53 | 2.3× slower |
| Apple Terminal | 906 | 27 | 4.4× slower |

Finding `src/lib.rs` in 4,096 saved rows of colored output takes **0.1 ms**.

Median of four sessions each, one for Apple Terminal. The JTerm sessions ran separately and took 146 to 271 ms. Display latency is not included. At an idle prompt Rio (44.6 µs) and Ghostty (44.8 µs) answered slightly faster than JTerm (47.2 µs). [All results and test conditions](docs/guide.md#performance)

A second test ran six other terminals next to JTerm on a busy M3 Ultra, 31 rounds in random order. Lower is better.

| | JTerm | Ghostty | Rio | Alacritty | kitty | WezTerm | iTerm2 | First |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| Launch to first prompt (ms) | 157 | 288 | 345 | 383 | 570 | 156 | 1,166 | Tie with WezTerm |
| Plain output, 2 MiB (ms) | 31.7 | 34.3 | 37.6 | 39.9 | 48.3 | 61.9 | 71.5 | Tie with Ghostty and Alacritty |
| Colored output, 1 MiB (ms) | 15.9 | 16.7 | 16.7 | 19.4 | 26.4 | 33.1 | 103.7 | Tie with Ghostty, Rio and Alacritty |
| UTF-8 output (ms) | 8.2 | 8.4 | 9.8 | 10.6 | 15.4 | 20.4 | 120.2 | Tie with Ghostty, Rio and Alacritty |
| Emoji output (ms) | 8.1 | 8.8 | 8.7 | 9.5 | 13.2 | 19.4 | 57.9 | Tie with Ghostty, Rio and Alacritty |
| Long lines (ms) | 9.2 | 8.3 | 8.3 | 9.4 | 14.2 | 19.2 | 35.0 | **Ghostty** |
| Full screen redraw (ms) | 8.8 | 8.1 | 9.2 | 13.2 | 11.5 | 29.6 | 34.7 | Tie with Ghostty and Rio |
| Scroll regions (ms) | 9.2 | 8.0 | 9.1 | 9.1 | 13.5 | 20.3 | 69.0 | **Ghostty** |
| Reply to a cursor query (µs) | 54 | 66 | 83 | 79 | 253 | 4,537 | 13,144 | **JTerm** |
| Memory while waiting (MiB) | 42 | 525 | 508 | 68 | 582 | 59 | 557 | **JTerm** |
| Memory right after 44 MiB of output (MiB) | 513 | 574 | 517 | 888 | 590 | 571 | 611 | Tie with Rio |
| CPU per MB of output (ms) | 22.7 | 35.5 | 11.8 | 20.2 | 19.0 | 43.9 | 171.8 | **Rio and kitty** |
| CPU at an idle prompt (ms/s) | 0.28 | 2.93 | 38.06 | 0.19 | 2.53 | 1.46 | 30.86 | **Alacritty** |

JTerm answers fastest here and waits with the least memory. Ghostty is faster with long lines and scroll regions. Rio and kitty use less CPU for the same output, and Alacritty uses less at an idle prompt.

A terminal counts as faster only with a 5% better median and at least 22 of 31 rounds won. Everything closer is a tie. The other output rows are 512 KiB each. Every terminal kept its own default window size. Launch times include a new home folder each time, and iTerm2 first asked to be moved to Applications. Memory is the footprint macOS reports for one tab. Apple Terminal is missing because it could not be tested on its own. [All rows and p95 values](Benchmarks/terminals-2026-12-26.csv)

We also compared the two builds from that test period on the same busy Mac in 31 randomized rounds.

| | Earlier build | Later build | Rounds won |
|---|---:|---:|---:|
| CPU per MB of output (ms) | 22.9 | 14.2 | 29 of 31 |
| Memory right after 44 MiB of output (MiB) | 487 | 373 | 31 of 31 |
| Memory between two rounds (MiB) | 64 | 53 | 31 of 31 |
| Scroll regions (ms) | 12.1 | 9.0 | 23 of 31 |
| Long lines (ms) | 10.7 | 8.6 | 24 of 31 |

Plain, colored, UTF-8 and emoji output, full screen redraw and the reply to a cursor query were ties. The other terminals did not run beside the new version, so compare these numbers only with each other.

### Parsing and drawing terminal output

On an M3 Ultra, JTerm parsed **8 MiB of plain logs in 1.65 ms**, down from 2.52 ms in `c201aee`. Ghostty VT 1.1.0 took 4.62 ms. With full scrollback, 8,192 separate 64-byte lines took 0.283 ms in JTerm and 0.417 ms in Ghostty. Single-byte writes were a tie. Peak memory for the [17 parser workloads](docs/guide.md#full-scrollback) fell from 5.33 to 3.91 MiB.

On a 164 × 48 grid, moving through saved output one line at a time took **2.16 µs per frame**, down from 64.89 µs. A full-page jump fell from 62.64 to 3.52 µs. Reusing an unchanged history view took 0.056 µs. [All 39 grid workloads](docs/guide.md#offscreen-grid-preparation) took 426 ms with 30 processes, down from 842 ms. Live scrolling on the largest grid slowed under load in that suite. A separate test of that case was inconclusive.

These December 29 measurements separate parsing from offscreen grid preparation. They exclude PTY delivery, GPU presentation and display latency. In 100 paired runs over real PTYs, median time for 30 sessions receiving Git output went from 2.19 to 2.16 ms. The terminal comparisons above used earlier builds.

## Why use JTerm

- **Two views of one shell.** ⌘D follows a build below while you read the errors above.
- **Search across colors.** ⌘F finds a path even when it changes color halfway.
- **Your windows come back.** Tabs, splits, titles and folders return after a restart, with fresh shells.
- **Marks, SSH and AppleScript.** Mark a row and jump back to it, open remote sessions and script every tab.
- **Private by default.** Terminal text is not saved to disk unless you turn it on.

[All shortcuts](docs/guide.md#shortcuts)

## For AI agents

**[Set up all three tools on a new Mac](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md)**. The guide covers installation, JCore, Codex and Claude Code skills, project-scoped MCP and a check for warm searches.

[`jterm-jobs`](Tools/Jobs/README.md) runs independent commands in parallel without opening a window. Use `run` for argument lists separated by `:::` and `sh` for shell expressions. Run `make jobs` to build the runner alone. From this checkout, use `.build/jterm-jobs` if the command is outside your `PATH`.

```sh
jterm-jobs run --jobs 2 git status --short ::: git log -1 --oneline
jterm-jobs --jobs 2 sh 'git diff --stat' 'cd Tools/Jobs && git ls-files src'
```

Set `--jobs N` once, before or after `run` or `sh`, to limit concurrency to 1–100 jobs. Without a mode, `jterm-jobs --jobs 2` reads JSON lines from standard input.

- **Side by side, read in order:** the jobs run at the same time and each result appears in the order you wrote it.
- **No lost failures:** every job shows its exit status, the last line names the failed ones, and the call returns the first failure. `a & b & wait` returns 0.
- **Short replies:** long output keeps its start and end. All of it is saved to a private file named in the reply. Use `--tail 5` for only the last lines of jobs that succeed, never `| head`: that stops unfinished jobs and hides failures.
- **Fits the Mac:** the number of jobs at once follows the free cores, and a busy Mac still runs several.
- **Fast reads:** with [JUtils](https://github.com/JudeMurphy/JUtils) loaded it answers **48,612 small file reads per second**. Starting macOS `head` each time reaches 5,584.

With one 16 MiB job and `--limit 0`, peak RSS fell from **36.63 to 20.61 MiB** and median time from **7.15 to 6.19 ms**. With 10 and 30 clients the medians went from 21.55 to 20.06 ms and 56.99 to 55.39 ms. A direct macOS `cat` took 2.43 ms for one client and Bash took 5.01 ms. Both skip ordered capture and status reporting. Small 4 KiB reports tied. [Method and scope](docs/guide.md#uncapped-job-output)

In [4,100 fresh sessions](docs/guide.md#simultaneous-first-reads) at widths 1, 10 and 30, **11 first reads failed before this change and none failed after it**. Successful reads took about the same time. JTerm now rechecks the same open library file if macOS temporarily rejects it.

For live output, cancellation or dependencies, reuse a private [JSON session](Tools/Jobs/README.md#session-contract) within one task, project and permission scope. With JCore installed, try these requests from the JTerm checkout.

```sh
jterm-jobs --jobs 2 <<'JSON'
{"op":"read","id":1,"reads":[["head","-n","1","Tools/Jobs/Cargo.toml"]]}
{"op":"read","id":2,"reads":[["understand","Tools/Jobs/src","dispatch"]]}
JSON
```

Match each `done` event by `id` and check `done.ok`. Job 1 reads the package header. Job 2 finds the runner’s `dispatch` method and returns surrounding code in `done.reply.results[0].context.snippets`.

The runner can combine up to four compatible queued single-file reads. If a read needs the result of an earlier job, add its ID to `after`. For example, `"after":[1]` waits for job 1 to succeed. JTerm runs programs with your file permissions and applies no filename filter.

Run a single command directly. For several short file reads, use one [JUtils](https://github.com/JudeMurphy/JUtils) batch or one read-only MCP request. See the [skill for Codex and Claude Code](.agents/skills/jterm/SKILL.md) and the [agent guide](docs/guide.md#run-an-agent-without-a-terminal).

## Concurrent terminal output

When five PTY readers each have at least 8 KiB buffered and need more input, JTerm lets macOS wake the readers for the next millisecond. This gives the writers more CPU time. An idle tab never counts toward the threshold.

For the compact row change alone, we compared `8d04494` to this build. Median milliseconds from 100 randomized pairs on the M3 Ultra with macOS 27.0.1 follow. Wall time ends after delivery through the parser and excludes drawing. CPU measures the terminal process across all its threads.

|Replay|1 PTY wall|10 PTYs wall|30 PTYs wall|30 PTYs CPU|
|---|---:|---:|---:|---:|
|less|0.243 → 0.209|4.56 → 4.54|19.54 → 19.35|120.4 → 119.9|
|vim|0.301 → 0.255|6.11 → 6.08|26.58 → 26.51|171.4 → 165.0|
|100 KB JSON|0.360 → 0.311|9.06 → 8.95|39.30 → 38.98|250.4 → 241.6|

A single PTY improved in 94, 95 and 89 pairs respectively. At 30 PTYs we saw little change in delivery or key echo. CPU varied across runs. Another 100 pairs with the universal parser libraries gave 114.2 → 124.2 ms of CPU for 30 less sessions, with 52 wins. These figures cover terminal tabs. Headless jobs and MCP use separate transports.

Run `python3 -I bench/run.py --reader 8d04494` from a full clone using Python 3.11 or newer. Supply only a trusted commit. The runner compiles each revision's own Rust engine and checks echoed keys, every byte, cursor positions and history lengths. With no commit, `--reader` still compares to [4468766](https://github.com/JudeMurphy/JTerm/commit/44687668368272e44e4faa5e2e0201e473c7b5ab). The [earlier results](https://github.com/JudeMurphy/JTerm/blob/8d04494/README.md#concurrent-terminal-output) cover the change to how PTY readers share CPU time.

An earlier 60-pair control removed all refill waits from the same engine, leaving macOS dispatch to schedule every read. For 100 KB JSON the adaptive reader took 0.38 vs 0.76 ms with one PTY. Immediate delivery still led with ten (7.49 vs 8.96 ms) and thirty (35.36 vs 36.86 ms). This is a comparison of reader policies inside JTerm.

## Rust, C and Blood

We kept the Rust and C engine. On 27 December 2026 we tested two changes against `28aa1af` on an Apple M3 Ultra running macOS 27.0.1 with rustc 1.100.0.

**A. History and wrapping.** Packing non-English rows cut peak memory from 23.5 to 5.5 MiB on a 5.16 MiB log. Our engine replay took 10.2% less time on multibyte text. Skipping complete wraps on long lines cut median time for one JSON session by 16.2%.

**B. Erasing rows.** We tracked which cells at the end of a row were already blank. These are median session times in milliseconds with A, then A+B, from 300 pairs per cell. We timed the request through the last session receiving its output, before drawing.

|Recording|1 session|8 sessions|30 sessions|
|---|---:|---:|---:|
|less|0.361 → 0.298|5.54 → 5.13|31.26 → 30.33|
|vim|0.407 → 0.370|6.59 → 6.36|39.61 → 40.11|
|top|0.017 → 0.018|0.067 → 0.067|0.208 → 0.207|
|git log --color|0.037 → 0.035|0.207 → 0.201|0.802 → 0.784|

We found no clear gain for top or for vim at 30 sessions. At 30, vim’s p95 rose 5.5%, with a 95% interval from −2.6% to +11.4%. For A, the Cargo log p95 at 30 sessions rose 22% in 30 pairs (0.59 → 0.72 ms). A separate 600-pair wrap test went from 1.96 to 1.80 ms. That result remains open.

**Engine only.** At 4 KiB per chunk, B raised throughput from 331 to 517 MB/s for less, 432 to 563 for vim, 673 to 715 for top and 500 to 547 for Git. These figures exclude the terminal connection and display.

**Blood v0.0.25.** Blood’s VT engine produced different screen or history state in 15 of 18 cases, so we excluded those timings. With the same picture on a text interface at 4 KiB, JTerm measured about 262 MB/s and Blood 522 MB/s. JTerm resized faster on five of six inputs, though the retained histories differed. Using Blood only to erase JTerm cells was 3–13% slower on five recordings. Its pre-alpha static library requires Apple silicon and macOS 15 or later.

No startup change beat 5%. Metal and macOS integration stayed unchanged. We built for Intel but ran only on Apple silicon. We measured neither a visible window nor a physical keyboard.

Run `python3 -I bench/run.py` from a full clone with Python 3.11+, Xcode tools and Rust. It reconstructs the original experiment from `28aa1af` and `efaa6cb` and compares the latter with the working tree separately. It generates fresh inputs, including sample text for less and vim and synthetic substitutes for process lists and Git output. Before timing JTerm throughput it compares the resized screen, history and cursor in a separate run. For Blood, add `--blood KIT SOURCE` with the [macos-arm64 archive](https://github.com/anomalyco/blood/releases/tag/v0.0.25) and [tagged source](https://codeload.github.com/anomalyco/blood/tar.gz/refs/tags/v0.0.25). Both hashes are checked before building in a temporary folder.

## Install

When updating the command-line tools, use `make agent jobs`. Each helper replaces its previous version only after both Mac architectures and the signature pass verification. In [six simulated failures](Tests/Publish.py), the previous build lost the installed file in all six cases. The new build preserved it in all six. Active clients continued working in separate tests with 1, 10 and 30 clients.

Follow the [combined setup guide](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md) for agent work. Then verify that `jterm-exec` can launch a program and `jterm-jobs` can complete two JCore reads. This check runs without opening a window.

```sh
python3 -I "$HOME/.local/share/jude-tools/JUtils/scripts/check-agent-tools.py"
```

### Build the windowed app

You need Xcode or its Command Line Tools, and rustup.

```sh
git clone https://github.com/JudeMurphy/JTerm.git
cd JTerm
rustup target add aarch64-apple-darwin x86_64-apple-darwin
make -j4
open .build/JTerm.app
```

Builds for macOS 11 or later on Apple Silicon and Intel. Tested on an M4 with macOS 26.6.2, not yet on Intel.

---

[Full guide](docs/guide.md) · [Benchmarks](docs/guide.md#performance) · [Verification](Verification.md) · [JBash](https://github.com/JudeMurphy/JBash) · [JUtils](https://github.com/JudeMurphy/JUtils)

Includes a modified [libvterm](https://launchpad.net/libvterm) by Paul Evans under its [MIT license](vendor/LICENSE).
