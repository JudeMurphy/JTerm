<h1 align="center">
  <img src="docs/images/jterm.webp" width="100%" alt="JTerm, a terminal for macOS by Jude Murphy">
</h1>

**A native macOS terminal that finishes 401,408 lines of output in 0.20 seconds.** Rust reads the output, Metal draws the whole grid in one call. It outran every terminal we tested.

## How it compares

The same 24.5 MiB of plain text, colors and UTF-8, on the same M4 MacBook Air. **Improvement** is how much faster JTerm is than that terminal.

| Terminal | Time | Speed | Improvement |
|---|---:|---:|---:|
| **JTerm** | **204 ms** | **120 MiB/s** | **Fastest** |
| Rio | 274 ms | 89 MiB/s | 1.3× faster |
| Ghostty | 278 ms | 88 MiB/s | 1.4× faster |
| kitty | 460 ms | 53 MiB/s | 2.3× faster |
| Apple Terminal | 906 ms | 27 MiB/s | 4.4× faster |

Finding `src/lib.rs` in 4,096 saved rows of colored output takes **0.1 ms**.

Median of four sessions each, one for Apple Terminal. The JTerm sessions ran separately and took 146 to 271 ms. Display latency is not included. At an idle prompt Rio (44.6 µs) and Ghostty (44.8 µs) answered slightly faster than JTerm (47.2 µs). [All results and test conditions](docs/guide.md#performance)

## What you get

- **Two views of one shell.** ⌘D follows a build below while you read the errors above.
- **Search across colors.** ⌘F finds a path even when it changes color halfway.
- **Your windows come back.** Tabs, splits, titles and folders return after a restart, with fresh shells.
- **Marks, SSH and AppleScript.** Mark a row and jump back to it, open remote sessions and script every tab.
- **Private by default.** Terminal text is not saved to disk unless you turn it on.

[All shortcuts](docs/guide.md#shortcuts)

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

## For AI agents

[`jterm-jobs`](Tools/Jobs/README.md) runs builds and tests side by side with live output, cancellation and dependencies, without opening a window. With [JUtils](https://github.com/JudeMurphy/JUtils) loaded, it answers **48,612 small file reads per second**. Starting macOS `head` each time reaches 5,584.

The [JTerm skill](.agents/skills/jterm/SKILL.md) works in Codex and Claude Code. [Agent guide](docs/guide.md#run-an-agent-without-a-terminal)

---

[Full guide](docs/guide.md) · [Benchmarks](docs/guide.md#performance) · [Verification](Verification.md) · [JBash](https://github.com/JudeMurphy/JBash) · [JUtils](https://github.com/JudeMurphy/JUtils)

Includes a modified [libvterm](https://launchpad.net/libvterm) by Paul Evans under its [MIT license](vendor/LICENSE).
