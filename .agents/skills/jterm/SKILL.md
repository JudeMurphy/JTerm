---
name: jterm
description: Run several independent commands at the same time on macOS with jterm-jobs, each with its own output, time and exit code, without a window. Use it in place of "a & b & wait" and loops over slow commands. Also for the visible JTerm terminal when asked, and when asked to install, set up, update, check or remove JTerm, JBash or JUtils, in any wording.
metadata:
  version: "1.0.2"
---

# JTerm

For many simultaneous workers returning large files, drain each event stream while jobs run. If output stalls, compare private Unix socket pairs with pipes on your workload. Small reads may see no benefit.

`~/.local/bin/jterm-jobs` runs commands side by side. Results come back in the given order with an exit code each, and the call returns the first failure. Open no window unless the person asks for one.

Use the shared JUtils MCP tool `jutils_read` for known project files. When an approved command needs live output, use `jterm-jobs` directly. Match each JSON event by ID, wait for `done`, and check the status. A `queued` event only confirms acceptance. Use `jterm-jobs --version` or `jterm-exec --version` to check a helper without starting a session.

| You want to | Use | Instead of |
| --- | --- | --- |
| Run independent commands at once | `jterm-jobs run --jobs 4 npm run lint ::: npm run types ::: cargo check` | `a & b & wait`, which returns 0 when a job fails |
| The same with pipes or `&&` | `jterm-jobs sh --jobs 4 'cd api && make check' 'git log --oneline \| head -5'` | A loop over slow commands |
| Get a shorter answer | `--tail 5`: only the last lines of jobs that succeed. `--limit 2000`: fewer bytes of each | `\| head` or `\| tail`, which hide the exit code and can stop jobs |
| Follow output live, cancel, or let one job wait for another | `jterm-jobs --jobs 4` with one JSON object per line | Background scripts of your own |
| Run several short reads | `jutils batch` or MCP `jutils_read`, see the skill `jutils` | A job for each read |
| Give a tool that asks for JTerm its entry point | `jterm-exec /absolute/program ARG` | |
| Show a terminal, on request only | `open -a JTerm` | |

## Know this

- The last line says `all ok` or names the failed jobs. Long output is cut in the middle and the answer names a private file with all of it. Read that file, do not run the job again.
- `sh` lines see exported variables only, not functions or plain variables of your shell.
- Each command needs the same approval as when it runs alone. Heavy tests and builds keep the runner of the project, which can be one of the commands.
- Commands that write the same files are not independent. Run them one after the other.

## More, only when needed

- [Details](references/details.md): the JSON session, reads inside the runner, the visible terminal, AppleScript, checks of the JTerm project itself.
- **Install, set up, update, check, remove** any of the three tools: [setup guide](https://github.com/JudeMurphy/JUtils/blob/main/docs/agent-setup.md), or `~/.local/share/jude-tools/JUtils/docs/agent-setup.md`.
