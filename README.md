![JTerm, a terminal for macOS by Jude Murphy](docs/images/jterm.jpg)

**Run three checks in one tool call. See every exit code.** JTerm is a macOS terminal with a headless job runner. An agent can run commands in parallel without opening a window.

[Install](#install) · [Agent skill](.agents/skills/jterm/SKILL.md) · [Benchmarks](#benchmarks) · [Mac app](docs/guide.md#build-and-run)

## For AI agents

Run this inside any Git checkout. Each command gets its own heading, elapsed time and exit code.

```sh
~/.local/bin/jterm-jobs run --jobs 3 --tail 5 \
  git status --short ::: git diff --stat ::: git log -1 --oneline
```

If the second job fails, the third still runs. JTerm prints results in the order you asked for them and exits with the first failure in that order. `--tail 5` shortens successful output and saves the rest in a private file. Failed jobs keep their usual reports.

| Task | Use |
|---|---|
| Run independent programs directly | `jterm-jobs run` with `:::` between commands |
| Run pipelines or commands joined by `&&` | `jterm-jobs sh` with one quoted line per job |
| Stream output, cancel work or wait for a dependency | A [JSON session](Tools/Jobs/README.md#json-session) |
| Read several files repeatedly | [JCore reads](Tools/Jobs/README.md#in-process-reads) inside the running session |

JTerm runs programs with your permissions. For read-only access, connect [JUtils MCP](https://github.com/JudeMurphy/JUtils/blob/main/docs/worker.md#codex-and-claude-code) directly over pipes. Keep MCP messages out of the human-readable job reports.

### Read a file without starting another process

Start `~/.local/bin/jterm-jobs --jobs 1` in the JTerm checkout. When `ready.jcore` is true, send this JSON line to get the first line and the line count together.

```json
{"op":"read","id":1,"reads":[["head","-n","1","Engine.rs"],["wc","-l","Engine.rs"]]}
```

Check `done.ok` and both read statuses. For [short log previews](docs/guide.md#search-without-line-numbers), `-N` omits line numbers. Omitting six-digit line numbers cut five warnings from 105 to 70 bytes of text.

## Benchmarks

**One agent previewed four source files in [0.209 ms](docs/guide.md#search-without-line-numbers)** in a running JCore session. Launching JUtils for the same lines took 2.744 ms.

| Agents | Launch JUtils | Reuse JCore |
|---:|---:|---:|
| 1 | 19.00 ms | **6.44 ms** |
| 10 | 40.88 ms | **23.82 ms** |
| 30 | 145.82 ms | **73.33 ms** |

Each agent made five requests with one job slot. Times include startup and shutdown for all agents. These are medians from 17 randomized rounds on an M3 Ultra, using JUtils `5dbd3e6` as the baseline.

A separate [first-line read test](docs/guide.md#background-job-throughput) reached **48,612 reads/s** with 100 requests in flight, 8.7× the rate of macOS `head`.

### Mac terminal

JTerm had the fastest cursor reply (**54 µs**) and lowest idle memory (**42 MiB**) [among seven terminals](bench/results.md#how-it-compares). It [parsed 8 MiB of plain logs](bench/results.md#parsing-and-drawing-terminal-output) in **1.65 ms**, 2.8× faster than Ghostty VT. With drawing off, [30 tabs replaying JSON](bench/results.md#concurrent-terminal-output) finished in **11.29 ms**, down from 48.35 ms on `f993f56`.

## Install

macOS · Apple Silicon or Intel · Xcode Command Line Tools · [rustup](https://rustup.rs/) · Python 3.9+

Already installed? [Check or update the existing tools](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md). [Build the Mac app](docs/guide.md#build-and-run)

On a fresh Mac, clone JUtils and review the [installer](https://github.com/JudeMurphy/JUtils/blob/main/scripts/install-agent-tools.sh).

```sh
dir="$HOME/.local/share/jude-tools/JUtils"
git clone https://github.com/JudeMurphy/JUtils.git "$dir"
```

Run the reviewed installer as your own user. It builds JBash, JUtils and JTerm’s headless tools and links their skills for Codex and Claude Code.

```sh
sh "$HOME/.local/share/jude-tools/JUtils/scripts/install-agent-tools.sh" &&
  python3 -I "$HOME/.local/share/jude-tools/JUtils/scripts/check-agent-tools.py"
```

[All benchmarks](bench/results.md) · [Shortcuts](docs/guide.md#shortcuts) · [Job runner](Tools/Jobs/README.md) · [libvterm license](vendor/LICENSE)
