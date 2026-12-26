![JTerm, a terminal for macOS by Jude Murphy](docs/images/jterm.jpg)

**A native macOS terminal that finishes 401,408 lines of output in 0.20 seconds.** Rust reads the output, Metal draws the whole grid in one call. No terminal we tested got through output faster, and none used less memory while waiting.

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

A second test ran six terminals next to JTerm on a busy M3 Ultra, 31 rounds in random order. Lower is better.

| | JTerm | Ghostty | Rio | Alacritty | kitty | WezTerm | iTerm2 | First |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| Plain output, 2 MiB (ms) | 29.4 | 34.3 | 37.6 | 39.9 | 48.3 | 61.9 | 71.5 | Tie with Ghostty and Rio |
| Full screen redraw, 512 KiB (ms) | 7.0 | 8.1 | 9.2 | 13.2 | 11.5 | 29.6 | 34.7 | Tie with Ghostty |
| Launch to first prompt (ms) | 163 | 288 | 345 | 383 | 570 | 156 | 1,166 | Tie with WezTerm |
| Reply to a cursor query (µs) | 50 | 66 | 83 | 79 | 253 | 4,537 | 13,144 | **JTerm** |
| Memory while waiting (MiB) | 42 | 525 | 508 | 68 | 582 | 59 | 557 | **JTerm** |
| Memory right after 44 MiB of output (MiB) | 513 | 574 | 517 | 888 | 590 | 571 | 611 | Tie with Rio |
| CPU per MB of output (ms) | 19.8 | 35.5 | 11.8 | 20.2 | 19.0 | 43.9 | 171.8 | **Rio** |
| CPU at an idle prompt (ms/s) | 0.38 | 2.93 | 38.06 | 0.19 | 2.53 | 1.46 | 30.86 | **Alacritty** |

A place counts as first only with a 5% better median and 22 of 31 rounds won against every other terminal. Rio uses less CPU for the same output, and Alacritty used less at an idle prompt. Launch times include a new home folder each time, and iTerm2 first asked to be moved to Applications. Memory is the footprint macOS reports for one tab. JTerm drops to 42 MiB within about a second of its last frame. Every terminal kept its own default window size. This was a development build of JTerm (545c273). Apple Terminal is missing because it could not be tested on its own. [All rows and p95 values](Benchmarks/terminals-2026-12-26.csv)

## Why use JTerm

- **Two views of one shell.** ⌘D follows a build below while you read the errors above.
- **Search across colors.** ⌘F finds a path even when it changes color halfway.
- **Your windows come back.** Tabs, splits, titles and folders return after a restart, with fresh shells.
- **Marks, SSH and AppleScript.** Mark a row and jump back to it, open remote sessions and script every tab.
- **Private by default.** Terminal text is not saved to disk unless you turn it on.

[All shortcuts](docs/guide.md#shortcuts)

## For AI agents

An agent doesn't need a window to run work. [`jterm-jobs`](Tools/Jobs/README.md) runs several commands in one call:

```sh
jterm-jobs run git status --short ::: npm run lint ::: wc -l src/app.ts
jterm-jobs sh 'git log --oneline | head -5' 'cd api && make check'
```

- **Side by side, read in order:** the jobs run at the same time and each result appears in the order you wrote it.
- **No lost failures:** every job shows its exit status, the last line names the failed ones, and the call returns the first failure. `a & b & wait` returns 0.
- **Short replies:** long output keeps its start and end. All of it is saved to a private file named in the reply.
- **Fits the Mac:** the number of jobs at once follows the free cores.
- **Fast reads:** with [JUtils](https://github.com/JudeMurphy/JUtils) loaded it answers **48,612 small file reads per second**. Starting macOS `head` each time reaches 5,584.

For live output, cancellation and jobs that wait for others, the same program takes [JSON lines](Tools/Jobs/README.md#session-contract). Build it alone with `make jobs`.

For a single command, start it directly, that is faster. There is a [skill](.agents/skills/jterm/SKILL.md) for Codex and Claude Code and an [agent guide](docs/guide.md#run-an-agent-without-a-terminal).

## Install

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
