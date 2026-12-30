![JTerm, a terminal for macOS by Jude Murphy](docs/images/jterm.jpg)

**Fastest cursor reply and lowest idle memory** [among seven terminals](bench/results.md#how-it-compares). Run AI agents in parallel without opening a window or losing an exit code.

| Workload | JTerm | Speedup |
|---|---:|---:|
| [JCore reads](docs/guide.md#background-job-throughput) | 48,612/s | **8.7×** vs head |
| [Parse 8 MiB](bench/results.md#parsing-and-drawing-terminal-output) | 1.65 ms | **2.8×** vs Ghostty VT |
| [30 busy tabs](bench/results.md#concurrent-terminal-output) | 11.29 ms | **4.3×** vs `f993f56` |

Reads ran 100 at a time. The 30-tab test replayed JSON without drawing.

## Install

macOS · Apple Silicon or Intel · Xcode Command Line Tools · [rustup](https://rustup.rs/) · Python 3.9+

```sh
dir="$HOME/.local/share/jude-tools/JUtils"
git clone https://github.com/JudeMurphy/JUtils.git "$dir" &&
  sh "$dir/scripts/install-agent-tools.sh"
```

The [installer](https://github.com/JudeMurphy/JUtils/blob/main/scripts/install-agent-tools.sh) builds JBash, JUtils and JTerm’s headless tools and links the [JTerm skill](.agents/skills/jterm/SKILL.md) for Codex and Claude Code.

[Updates](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md) · [Build the Mac app](docs/guide.md#build-and-run)

## For AI agents

Use [jterm-jobs](Tools/Jobs/README.md) for parallel commands and a [JCore session](Tools/Jobs/README.md#in-process-reads) for repeated reads. For large logs, [request the last five matching lines](docs/guide.md#search-without-line-numbers). Omitting six-digit line numbers reduced five short warnings from **105 to 70 text bytes**.

For a single agent [previewing four source files](docs/guide.md#search-without-line-numbers) in a running session, an in-process JCore read took **0.209 ms**. Launching JUtils `5dbd3e6` for the same lines took 2.74 ms. The five-request session including startup and shutdown fell from 19.00 to 6.44 ms.

JTerm uses your permissions. JUtils MCP provides read-only access. Use [Codex project settings](https://github.com/JudeMurphy/JUtils/blob/main/docs/worker.md#codex-and-claude-code) or run this in the approved project for Claude Code.

```sh
claude mcp add --transport stdio --scope local jutils -- \
  "$HOME/.local/bin/jutils-agent" --mcp --root "$(pwd -P)"
```

[All benchmarks](bench/results.md) · [Shortcuts](docs/guide.md#shortcuts) · [Job runner](Tools/Jobs/README.md) · [libvterm license](vendor/LICENSE)
