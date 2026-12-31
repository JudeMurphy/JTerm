![JTerm, a terminal for macOS by Jude Murphy](docs/images/jterm.jpg)

**A fast, native terminal for your Mac, and a way for AI agents to run many jobs at once.**

A terminal is the window where you type commands to your computer. JTerm is a new one, built with Rust and Apple's Metal graphics. It also comes with `jterm-jobs`, a small tool that runs several commands side by side without opening a window.

[Get the app](#get-the-mac-app) · [Get the agent tools](#get-the-agent-tools) · [All benchmarks](bench/results.md)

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

One [installer](https://github.com/JudeMurphy/JUtils/blob/main/scripts/install-agent-tools.sh) sets up `jterm-jobs`, JUtils and JBash, plus the skills that teach Claude Code and Codex to use them. It also needs Python 3.9 or newer.

```sh
dir="$HOME/.local/share/jude-tools/JUtils"
git clone https://github.com/JudeMurphy/JUtils.git "$dir"
sh "$dir/scripts/install-agent-tools.sh"
```

## The family

| Tool | What it does |
|---|---|
| **JTerm** | Runs your commands, many at a time |
| [JUtils](https://github.com/JudeMurphy/JUtils) | Finds and reads things in files, fast |
| [JBash](https://github.com/JudeMurphy/JBash) | Runs shell scripts with less waiting |

[Guide](docs/guide.md) · [Job runner](Tools/Jobs/README.md) · [Agent skill](.agents/skills/jterm/SKILL.md) · [Update the tools](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md) · [libvterm license](vendor/LICENSE)
