<p align="center">
  <img src="docs/jterm.png" width="112" height="112" alt="JTerm app icon">
</p>

<h1 align="center">JTerm</h1>

<p align="center">
  <strong>A native macOS terminal tuned for the Apple M4</strong><br>
  Handwritten ARM64 assembly · Metal rendering · AppKit windows
</p>

<p align="center">
  <a href="#build-and-run">Get started</a> ·
  <a href="#performance">Benchmarks</a> ·
  <a href="#working-in-jterm">Workflows</a> ·
  <a href="#shortcuts">Shortcuts</a> ·
  <a href="#applescript">AppleScript</a> ·
  <a href="#inside-jterm">Inside JTerm</a>
</p>

**401,408 lines in 187 milliseconds.** In a 24.5 MiB mixed-output test on an Apple M4, JTerm delivered **1.47× Rio’s throughput**, **1.49× Ghostty’s**, **2.46× kitty’s** and **4.84× Apple Terminal’s**.

[Compare all five terminals](#output-processing-time) · [Previous build vs. current build](#what-changed-in-jterm)

JTerm is built for the moment a build log starts scrolling faster than you can read it. Split the view to inspect the first failure while the latest output keeps moving below. Mark a line, open another tab in the same directory, then save the whole workspace for tomorrow.

## Build and run

JTerm 0.2 targets **Apple M4 and macOS 26**. The [Makefile](Makefile) uses Apple Clang with `-mcpu=apple-m4`. Install Xcode or the Command Line Tools with the macOS 26 SDK. The terminal engine ships in the repository, so there are no packages to fetch after cloning.

```sh
git clone https://github.com/JudeMurphy/JTerm.git
cd JTerm
make
open .build/JTerm.app
```

The default build uses an ad hoc signature. For the [tested signing setup](Verification.md#reliability-and-memory), run `security find-identity -v -p codesigning`, put the 40-character fingerprint of your chosen Apple Development identity on one line in `.signing-identity`, then run `make` again. Both app bundles use this Git-ignored file. Use a single `-` to return to ad hoc signing.

Launch the bundle with Finder or `open` so macOS registers it. To install, run `open .build` and drag `JTerm.app` into your Applications folder. To update a clean checkout, run `git pull --ff-only` and `make`, then quit JTerm and replace the installed copy.

Each new session starts `/bin/zsh` as a login shell and reads your usual startup files. JTerm sets `TERM=xterm-256color`, `COLORTERM=truecolor` and `TERM_PROGRAM=JTerm`. Press **⌘I** to check the foreground process, terminal device, grid size, history usage and working directory.

## Performance

### What changed in JTerm

JTerm now reads from the shell while the main thread processes the previous chunk. When a burst fills more than a screen, JTerm can keep complete lines in scrollback as text and decode them when you scroll, search or resize. [Metal still draws the grid in one call](#inside-jterm).

We ran the [previous build](https://github.com/JudeMurphy/JTerm/commit/09fac43270e3acff3136c1536b6841c9476064f9) and [optimized build](https://github.com/JudeMurphy/JTerm/commit/9876979095fa04869195234350308c33a632694e) on the same M4. Each test processed 24.5 MiB of ASCII, ANSI color and UTF-8 output.

| Test | Previous | Optimized | Speedup |
| --- | ---: | ---: | ---: |
| **Live app · 21 bursts, one cursor reply per burst** | 511.28 ms | **187.16 ms** | **2.73×** |
| Live app · continuous output, one final reply | 196.53 ms | 65.06 ms | 3.02× |
| [Parser only](Benchmarks/Parser.c) · input supplied directly in memory | 134.80 ms | 21.27 ms | 6.34× |

The live tests start the timer at the first write of each burst and stop it when the terminal replies with the cursor position. The parser test skips the pseudo-terminal, window and renderer. All three exclude shell startup, command execution and the time until pixels appear on screen.

Across four sessions per build, median app CPU time for the 21 bursts fell from **547.0 to 307.1 ms**. Idle cursor replies took slightly longer at the median (35.0 → 42.3 µs) and improved at the 95th percentile (66.7 → 56.2 µs). [Paired results and test procedure](Verification.md#output-optimization)

### Output processing time

**JTerm finished the [21-burst workload](Throughput.c) in 187.16 ms.** Rio was the closest at 274.20 ms, a difference of 87.04 ms. The other four apps ran in an [earlier comparison](Verification.md#all-session-totals-in-milliseconds) on this Mac. Apple Terminal had one recorded session.

Each workload column shows the median time for one burst. The total covers all 21 timed bursts, seven per workload. For the same amount of output, dividing another terminal’s total by JTerm’s gives JTerm’s throughput advantage. The last column shows how much less time JTerm took.

| Terminal | Sessions | ASCII 2 MiB | ANSI color 1 MiB | UTF-8 512 KiB | Total 24.5 MiB | Time saved by JTerm |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **JTerm** | 4 | 13.71 ms | 8.13 ms | 5.04 ms | **187.16 ms** | — |
| Rio 0.5.32 | 4 | 17.98 ms | 11.04 ms | 12.16 ms | 274.20 ms | **32%** |
| Ghostty 1.4.0 | 4 | 20.31 ms | 12.87 ms | 6.94 ms | 278.31 ms | **33%** |
| kitty 0.51.1 | 4 | 30.57 ms | 23.07 ms | 12.07 ms | 459.67 ms | **59%** |
| Apple Terminal 2.15 | 1 | 53.63 ms | 49.33 ms | 26.14 ms | 905.85 ms | **79%** |

### Response time, CPU and memory

The cursor query measures a round trip through the terminal while idle. CPU time covers the terminal process. Memory columns show physical footprint.

| Terminal | Cursor query | App CPU time | Idle | Peak | After 2 s |
| --- | ---: | ---: | ---: | ---: | ---: |
| JTerm optimized | 42.3 µs | 307.1 ms | 47.4 MiB | 120.9 MiB | 72.0 MiB |
| Rio 0.5.32 | 44.6 µs | 317.8 ms | 95.8 MiB | 107.2 MiB | 107.2 MiB |
| Ghostty 1.4.0 | 44.7 µs | 676.1 ms | 112.2 MiB | 161.5 MiB | 115.7 MiB |
| kitty 0.51.1 | 237.5 µs | 658.0 ms | 129.7 MiB | 140.3 MiB | 140.3 MiB |
| Apple Terminal 2.15 | 137.6 µs | 1,006.1 ms | 58.8 MiB | 168.7 MiB | 101.7 MiB |

All five apps used a 104 × 29 grid on an Apple M4 with 24 GB of memory and macOS 26.6.2. Fonts and scrollback limits differed. Figures are medians across sessions. Warm-ups and pauses are excluded. The [original five-terminal comparison](Verification.md#five-terminal-comparison) includes the earlier JTerm results.

[Run the comparison yourself](#reproduce-the-benchmarks)

## Working in JTerm

### Read two parts of one log

Press **⌘D** to open a second view of the same shell. Scroll back in the upper pane while the lower pane follows new output. Both views share one process and have independent scroll positions. Press **⇧⌘D** to close the upper pane or **⌘T** for an independent shell.

Use **⌘U** to mark the cursor row before starting a long command. Jump between marks with **⌘[** and **⌘]**. Press **⌘F** to open inline Find, **Return** to search or **Escape** to cancel. Search covers the screen and scrollback case-insensitively, one display row at a time. Select an error and press **⌘S** to save just that selection as UTF-8. With no selection, JTerm exports all available text.

### Bring a project back tomorrow

1. Open a tab for each directory you use. New tabs and windows inherit the active shell’s directory by default. A missing directory falls back to your home folder.
2. Give tabs descriptive titles with **⇧⌘I**, then choose **Window Groups → Save Window Group…**. Selecting the group later opens it alongside your current windows.
3. For automatic restoration, leave the windows open and quit with **⌘Q**. JTerm remembers window positions, tabs, active selections, splits, titles, directories, profiles and font sizes. Closing the last window clears the automatic layout.

**Restoration starts fresh shells.** JTerm cannot resume running processes, SSH connections or environment changes. It never replays commands from a saved layout. Save work before quitting. The close warning checks foreground jobs and can miss background work.

### Make the terminal yours

Choose **Graphite** or **Paper** from **Profiles**. Open **Settings** with **⌘,** to edit the font, text, background, cursor and selection colors. Save under a new name to create a default profile. The **Profiles** menu imports and exports these appearance settings in Apple Terminal’s `.terminal` format. JTerm ignores embedded startup commands.

Settings also control directory inheritance, Option as Meta, audible and visual bells, and automatic restoration. New sessions keep up to **4,096 rows** of scrollback by default. Set the limit to zero to disable history for new sessions.

### Connect and move text

Choose **Shell → New Remote Connection…** and enter a destination such as `user@host` or an SSH config alias. JTerm opens a new shell and runs `ssh` with that destination. For custom flags, use the shell directly.

Drag files from Finder to insert shell-quoted paths. JTerm asks before pasting text containing line breaks and supports bracketed paste when the receiving program enables it. Hold **Shift** while selecting text in a program that captures the mouse.

## Shortcuts

| Action | Keys |
| --- | --- |
| New window · New tab · Close | ⌘N · ⌘T · ⌘W |
| Next tab · Previous tab · Jump to tab | ⌃Tab · ⌃⇧Tab · ⌘1 through ⌘9 |
| Split view · Close split | ⌘D · ⇧⌘D |
| New command · SSH connection | ⇧⌘N · ⇧⌘K |
| Inspect session · Edit title | ⌘I · ⇧⌘I |
| Find · Next match · Previous match | ⌘F · ⌘G · ⇧⌘G |
| Add mark · Previous mark · Next mark | ⌘U · ⌘[ · ⌘] |
| Oldest output · Live prompt | ⌘Home · ⌘End |
| Scroll by page · Clear scrollback | ⌘Page Up or ⌘Page Down · ⌘K |
| Select all · Copy · Paste | ⌘A · ⌘C · ⌘V |
| Select a word · Select a row | Double-click · Triple-click |
| Export text · Print | ⌘S · ⌘P |
| Larger text · Smaller text · Reset size | ⌘+ · ⌘− · ⌘0 |
| Move by word · Interrupt · Send EOF | ⌥← or ⌥→ · ⌃C · ⌃D |
| Settings · Quit | ⌘, · ⌘Q |

## AppleScript

Open a project from Script Editor with a folder picker. This script starts a new shell, changes directories, names the tab and returns its terminal device. AppleScript quotes the path so spaces and apostrophes survive the trip to the shell.

```applescript
set projectPath to POSIX path of (choose folder with prompt "Open a project in JTerm")
tell application "JTerm"
    activate
    set projectTab to do script ("cd -- " & quoted form of projectPath & " && pwd")
    set custom title of projectTab to "Project"
    return tty of projectTab
end tell
```

The [scripting dictionary](JTerm.sdef) exposes windows, tabs, the selected tab, titles, working directories, foreground process, busy state, visible text and history. `do script` returns a tab reference immediately. The command may still be running.

With an explicit target, `do script "pwd" in front window` sends text and Return to the selected tab’s foreground program. Only grant automation access to apps you trust.

## Inside JTerm

**One triangle draws the entire terminal grid.** The [Metal shader](Grid.metal) maps each pixel to a cell, looks up the glyph in a texture and combines it with the cell’s colors, decorations and cursor. That takes one draw call per view update, regardless of the number of visible characters.

Follow a line of output from the shell to the screen.

| Stage | Implementation |
| --- | --- |
| [Read from the shell](Session.m) | A background reader gathers up to 64 KiB while the main thread parses earlier output. At most four chunks can wait for processing. Short replies go straight to the main queue. |
| [Scan printable text](ascii.S) | A handwritten ARM64 NEON loop checks 16 bytes at once and stops at control bytes, DEL or non-ASCII input. The tail loop stays within the bytes actually read. |
| [Update the screen](vendor/src/screen.c) | Eligible ASCII runs share a style and one damage rectangle. A full-screen upward scroll on the primary screen advances a row index, avoiding a copy of every visible row. |
| [Keep history](Terminal.c) | During bulk output, self-contained rows that scroll past the screen within a single batch can stay encoded until a search, resize or scroll needs them. Cursor motion, wrapping and complex control sequences use the regular parser. |
| [Render the view](Renderer.m) | Core Text rasterizes glyphs on demand into a Metal texture. Windows share a pipeline and command queue. The renderer rotates through three grid buffer slots and checks GPU completion before reuse. |

## Reproduce the benchmarks

From the checkout, run `make .build/throughput` once. Open a fresh window in each app, change to the checkout in each and match the output of `stty size`. The published comparison used `29 104` in rows-then-columns order.

Run the following command in each app, one at a time. Keep the window in front and avoid typing or resizing until the summary appears. **The test fills scrollback and clears the display.**

```sh
.build/throughput .build
```

Each run prints median milliseconds per burst, median MiB/s and the total time for all 21 measured bursts. It saves a uniquely named CSV in `.build/`. The CSV records burst times, cumulative CPU time, physical footprint, resident memory and peak footprint. Run zero is the warm-up for each workload. To reproduce the total, sum `elapsed_ms` for rows with `bytes > 0` and `run > 0`. Omit the directory argument to save in the system temporary directory.

Follow the [parser benchmark instructions](Verification.md#parser-only) to time the engine on the same mix of text. For a separate 10 MiB plain-text test, `make bench` compares a reference path against bulk ASCII handling, circular scrolling and batched history.

## Reliability and limits

| Command | Coverage |
| --- | --- |
| `bash Tests/Build.sh` | Clean parallel build, signed app replacement and preservation of the previous build on failure |
| `make test` | ARM64 scanner boundaries, wrapping, colors, UTF-8, alternate screen, history and resizing |
| `make sanitize` | AddressSanitizer and UndefinedBehaviorSanitizer across 100 engine lifecycles, 100,000 fragmented inputs and 7,700 resizes |
| `make check-app` | Temporary AppKit windows, inline Find, real shells, AppleScript, profiles, tabs, splits and restoration, with user shell startup files disabled |
| `bash Tests/Leaks.sh` | Standalone engine, change in leaks over 30 window lifecycles and a full test-process scan |

**Four leak checks reported zero leaked bytes** on the optimized Apple Development build. They covered the engine, 30 window lifecycles, the full test process and the installed app after the output benchmark. Ad hoc builds can still trigger App Intents connection leaks on macOS 26.6.2. See the [before and after scans](Verification.md#leak-retest) for the scope of these results.

The [engine tests](Tests.c) fed 7,200 rows through both batched and ordinary parsing, then compared the screen and retained history cell by cell after each batch. The [app test](Tests/AppTests.m) sent 8,192 numbered lines through a real shell and verified that the last 3,193 appeared in order.

JTerm 0.2 implements a subset of Apple Terminal’s features. The split has a fixed midpoint. Older scrollback retains its original column widths. Complex emoji, input methods, accessibility, keyboard mapping and scripting compatibility have known limits.

## Privacy and storage

Window titles and working directories can persist in local preferences. **Saving terminal text is off by default.** If you enable **Keep plain text on disk**, automatic restoration can save the last 65,536 UTF-16 code units per normal-screen tab, including any secrets printed there. Turning it off removes the saved automatic layout. Named window groups never save terminal text.

The bundled parser has no clipboard access. JTerm 0.2 has no automatic updater and has not undergone an independent security audit.

## Acknowledgments

JTerm includes a modified copy of Paul Evans’s [libvterm 0.3.3](https://launchpad.net/libvterm/trunk/v0.3/+download/libvterm-0.3.3.tar.gz) under its [MIT license](vendor/LICENSE). Local changes cover ASCII runs, scrolling, history storage, control sequence limits and decoder boundaries.

Upstream archive SHA-256

`09156f43dd2128bd347cbeebe50d9a571d32c64e0cf18d211197946aff7226e0`
