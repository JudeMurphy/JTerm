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

The table shows the version before the current one. Both versions side by side on the same busy Mac, 31 rounds in random order:

| | Before | Now | Rounds won |
|---|---:|---:|---:|
| CPU per MB of output (ms) | 22.9 | 14.2 | 29 of 31 |
| Memory right after 44 MiB of output (MiB) | 487 | 373 | 31 of 31 |
| Memory between two rounds (MiB) | 64 | 53 | 31 of 31 |
| Scroll regions (ms) | 12.1 | 9.0 | 23 of 31 |
| Long lines (ms) | 10.7 | 8.6 | 24 of 31 |

Plain, colored, UTF-8 and emoji output, full screen redraw and the reply to a cursor query were ties. The other terminals did not run beside the new version, so compare these numbers only with each other.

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
- **Short replies:** long output keeps its start and end. All of it is saved to a private file named in the reply. Use `--tail 5` for only the last lines of jobs that succeed, never `| head`: that stops unfinished jobs and hides failures.
- **Fits the Mac:** the number of jobs at once follows the free cores, and a busy Mac still runs several.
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
