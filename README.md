![JTerm, a terminal for macOS by Jude Murphy](docs/images/jterm.jpg)

**A fast, native terminal for your Mac, and a way for AI agents to run many jobs at once.**

> **Want to install this, or an AI agent asked to?** Go to [Install](#get-the-agent-tools). One command shows what your Mac still needs and what would change, before anything is installed. It only works on macOS 11 or later. The [window for people](#get-the-mac-app) is a separate step. If it is not clear which of the two is meant, ask.

A terminal is the window where you type commands to your computer. JTerm is a new one, built with Rust and Apple's Metal graphics. It also comes with `jterm-jobs`, a small tool that runs several commands side by side without opening a window.

[Get the app](#get-the-mac-app) · [Get the agent tools](#get-the-agent-tools) · [All benchmarks](bench/results.md)

## What’s new in 1.0.2

JTerm now avoids repeated writes while a program is too busy to read input. On an Apple M4, sending 8,192 individual characters to a stalled terminal took 1.62 ms, down from 4.38 ms before this change across 160 paired trials. Single sends took about the same time.

Check both helpers with `jterm-jobs --version` and `jterm-exec --version`. For project reads, use the [shared JUtils 1.0.2 MCP server](https://github.com/JudeMurphy/JUtils/blob/main/docs/worker.md#codex-and-claude-code). Run independent commands through `jterm-jobs` with separate approval.

## Why use it?

- **It's light.** One waiting tab used 42 MiB of memory, the least of the seven terminals we tested. WezTerm came next with 59 MiB, and Ghostty used 525 MiB.
- **It answers quickly.** It also had the fastest cursor reply in that test, at 54 millionths of a second.
- **It saves your agents time.** Claude Code, Codex and scripts can run independent checks together and see exactly which one failed.

Some races are ties, and other terminals win a few. [See every result](bench/results.md#how-it-compares).

## Try it

With the [agent tools](#get-the-agent-tools) installed, run this inside any Git project. It asks three questions at once.

```sh
~/.local/bin/jterm-jobs run --jobs 3 \
  git status --short ::: git diff --stat ::: git log -1 --oneline
```

`:::` separates the commands. Each one gets its own result, time and exit code, in the order you asked. If one fails, the others still finish.

## Get the Mac app

You need the Xcode Command Line Tools (`xcode-select --install`) and [rustup](https://rustup.rs/).

```sh
git clone https://github.com/JudeMurphy/JTerm.git
cd JTerm
rustup target add aarch64-apple-darwin x86_64-apple-darwin
make -j4
open .build/JTerm.app
```

Like it? Drag `JTerm.app` from the `.build` folder into Applications. Then learn the [shortcuts](docs/guide.md#shortcuts).

## Get the agent tools

One installer sets up JUtils, JBash and JTerm's job runner, plus the skills that teach Claude Code, Codex and other agents to use them. It needs a Mac with macOS 11 or later, the Xcode Command Line Tools and [rustup](https://rustup.rs/). First let it look. This only gets the source and shows what is missing and what would change.

```sh
dir="$HOME/.local/share/jude-tools/JUtils"
if [ "$(uname)" != Darwin ]; then echo 'These tools only work on macOS.'
elif ! xcode-select -p; then echo 'First run xcode-select --install and confirm the window that opens.'
elif if [ -d "$dir" ]; then git -C "$dir" pull --ff-only; else git clone https://github.com/JudeMurphy/JUtils.git "$dir"; fi
then sh "$dir/scripts/install-agent-tools.sh" --plan; fi
```

Happy with the plan? This installs it, tests it and asks before it touches the settings of your agents.

```sh
sh "$HOME/.local/share/jude-tools/JUtils/scripts/install-agent-tools.sh" --update
```

**AI agents:** show the plan to your user first. The [setup guide](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md) has the rest: one project over MCP, updates and how to remove everything.

## The family

| Tool | What it does |
|---|---|
| **JTerm** | Runs your commands, many at a time |
| [JUtils](https://github.com/JudeMurphy/JUtils) | Finds and reads things in files, fast |
| [JBash](https://github.com/JudeMurphy/JBash) | Runs shell scripts with less waiting |

[Guide](docs/guide.md) · [Job runner](Tools/Jobs/README.md) · [Agent skill](.agents/skills/jterm/SKILL.md) · [Update the tools](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md) · [libvterm license](vendor/LICENSE)
