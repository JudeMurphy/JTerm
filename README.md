![JTerm, a terminal for macOS by Jude Murphy](docs/images/jterm.jpg)

**A native macOS terminal that finishes 401,408 lines of output in 0.20 seconds.** Rust reads the output, Metal draws the whole grid in one call. It outran every terminal we tested.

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
