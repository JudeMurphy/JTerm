# JTerm for agents

A native macOS terminal (Objective-C, C, Metal and Rust), and without a window the job runner `jterm-jobs` and the terminal launcher `jterm-exec`.

## Tools

Asked to install, set up, update or remove these tools, in any wording? Follow the [setup guide](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md). macOS only. Show the plan of the installer to the person before you change anything.

- Run shell commands with JBash (`jbash -c '...'`), file reads, searches and edits with JUtils (`jutils batch`, `jutils grep`, `jutils edit`), and several light commands at once with JTerm (`jterm-jobs run`). The skills are in `.agents/skills/jterm` here and in the JUtils and JBash repositories. Use `/bin/bash` where a [known difference](https://github.com/JudeMurphy/JBash/blob/main/docs/compatibility.md) matters.
- Build with `make -j4` and test with `jutils run make test`. `make sanitize` runs the memory and thread checks.

## Rules

- Open no window unless the person asks for one. Use `jterm-jobs` and `jterm-exec`.
- Never lose output or an exit code. Results come in the order of the request, and the first failure is the exit code.
- End only processes that this program started, by their own number.
- Every fix gets a test that fails without it. Compare speed in alternating rounds and say how many.
- A new or changed option, limit or default changes `.agents/skills/jterm/SKILL.md` and `docs/guide.md` in the same commit.
