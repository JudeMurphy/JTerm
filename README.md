<h1 align="center">
  <img src="docs/images/jterm.webp" width="100%" alt="JTerm — Terminal for macOS by Jude Murphy">
</h1>

<p align="center">
  <a href="#build-and-run">Get started</a> ·
  <a href="#shortcuts">Shortcuts</a> ·
  <a href="#performance">Benchmarks</a> ·
  <a href="#reliability-and-limits">Verify</a>
</p>

**JTerm is a native terminal for Intel and Apple Silicon Macs.** Press **⌘D** to [split the view](#working-in-jterm). Watch a build run in one pane while you search earlier output in the other. Both panes share a single shell.

On an M4 MacBook Air, JTerm found `test failed` across 4,096 saved rows and the live screen in **0.435 ms**, down from 2.313 ms. [See the measurements](#performance) or [explore the implementation](#inside-jterm).

## Build and run

The [universal build](Makefile) targets **macOS 11 or later** on Metal-capable Intel and Apple Silicon Macs. Both slices are native and require no Rosetta. Runtime tests used an M4 on macOS 26.6.2. Intel GPUs, other Apple Silicon chips and earlier macOS versions remain untested.

Install Xcode or the Command Line Tools and rustup. The repository pins Rust 1.100.0. The Rust engine links directly into the app. AppKit and Metal handle windows and drawing, and the bundled C libvterm handles terminal state and complex control sequences.

```sh
git clone https://github.com/JudeMurphy/JTerm.git
cd JTerm
rustup target add aarch64-apple-darwin x86_64-apple-darwin
make -j4
lipo -archs .build/JTerm.app/Contents/MacOS/JTerm
open .build/JTerm.app
```

The default build uses an ad hoc signature. For the [tested signing setup](Verification.md#reliability-and-memory), run `security find-identity -v -p codesigning`, put the 40-character fingerprint of your chosen Apple Development identity on one line in `.signing-identity`, then run `make` again. Both app bundles use this Git-ignored file. Use a single `-` to return to ad hoc signing.

Launch the bundle with Finder or `open` so macOS registers it. To install, run `open .build` and drag `JTerm.app` into your Applications folder. To update a clean checkout, run `git pull --ff-only` and `make`, then quit JTerm and replace the installed copy. To roll back, quit the app and restore your saved bundle.

Each new session starts `/bin/zsh` as a login shell and reads your usual startup files. JTerm sets `TERM=xterm-256color`, `COLORTERM=truecolor` and `TERM_PROGRAM=JTerm`. Press **⌘I** to check the foreground process, terminal device, grid size, history usage and working directory.

### Use JBash and JUtils for a single command

With local builds of [JBash](https://github.com/JudeMurphy/JBash) and [JUtils](https://github.com/JudeMurphy/JUtils), try this from the JTerm checkout. Set the two paths to your builds. The command leaves the login shell and startup files unchanged.

```sh
JBASH=/path/to/JBash/target/universal/jbash
JUTILS=/path/to/JUtils/dist/jutils
"$JBASH" -c 'LC_ALL=C "$1" pipe grep -aF CFBundle "$2" :: wc -l' check "$JUTILS" Info.plist
```

## Performance

### Search, extraction and output

![JTerm on Apple M4 compared with 0d0f00c. First Find is 5.32× faster in the colored log and 1.02× faster in the mixed log. First Select All extraction is 1.18× faster.](docs/images/scrollback.svg)

**5.32× faster first Find on the colored log.** Every saved row contains `PASS test`. The only `test FAILED` appears on the live screen. Rust rules out saved rows missing a required character. Foundation still checks every candidate for a case-insensitive match. The separate mixed log has plain, styled and multilingual rows.

**22.85× faster repeated Select All extraction.** Copy, Save and Print can reuse saved text when the selection spans the whole terminal. The benchmark edits the live line between reads and verifies every character. It times building the string, excluding the clipboard, file writes and print dialogs.

The table compares [0d0f00c](https://github.com/JudeMurphy/JTerm/commit/0d0f00c) with this build. Ratios below 1× mean the current build took more time or memory.

| Operation | 0d0f00c | Current | Previous / current |
| --- | ---: | ---: | ---: |
| First Find for `test failed` | 2.313 ms | 0.435 ms | **5.32×** |
| First Select All extraction | 0.513 ms | 0.433 ms | 1.18× |
| Repeat extraction after a live edit | 226.23 µs | 9.90 µs | **22.85×** |
| First extraction of colored log | 0.422 ms | 0.431 ms | 0.98× |
| First Find in mixed log | 1.420 ms | 1.388 ms | 1.02× |
| Repeat Find | 10.55 µs | 10.60 µs | 1.00× |
| First mixed extraction after Find | 0.266 ms | 0.263 ms | 1.01× |
| Repeat mixed extraction | 9.650 µs | 9.850 µs | 0.98× |
| Parse 24.5 MiB in memory | 22.64 ms | 24.66 ms | 0.92× |
| Send 24.5 MiB through the PTY | 246.18 ms | 198.28 ms | 1.24× |
| Idle cursor reply | 67.67 µs | 30.10 µs | 2.25× |
| Idle cursor reply, p95 | 81.04 µs | 53.44 µs | 1.52× |
| Terminal CPU during burst test | 426.74 ms | 344.96 ms | 1.24× |
| Peak terminal memory footprint | 104.84 MiB | 110.72 MiB | 0.95× |

The parser-only test took 9% longer. Both parser executables had identical ARM64 machine code in their text sections. Peak footprint grew by about 6 MiB. PTY time fell in all four pairs, but individual sessions varied from 181 to 257 ms and the PTY reader is unchanged. Treat the output and cursor timings as observations. The largest gains were specific to search and repeated selection.

Results are medians from four alternating pairs of fresh processes at 104 × 29 on a 10-core Apple M4 with 24 GiB and macOS 26.6.2. The PTY timer stops at the terminal’s cursor reply and excludes display latency. CPU time includes warm-ups and draws. Peak memory is the terminal process’s lifetime peak footprint. Cursor p95 is the median of four per-session percentiles. [Inspect all eight sessions](Benchmarks/selection.csv) or [reproduce the comparison](Verification.md#reproduce-the-paired-run).

### Earlier five-terminal comparison

**Historical results.** The [17 earlier sessions](Benchmarks/earlier-terminals.csv) used the same grid and payload on this Mac. The competing terminals were measured separately. A fresh comparison with the current build remains unverified.

The earlier ARM64 build of JTerm processed **401,408 lines in 187 ms**. Its [24.5 MiB workload](Throughput.c) ran at **1.47× Rio’s throughput**, **1.49× Ghostty’s**, **2.46× kitty’s** and **4.84× Apple Terminal’s**. Both tables below report that earlier round.

| Terminal | Total time | Throughput | Time saved by JTerm |
| --- | ---: | ---: | ---: |
| **JTerm** | **187.16 ms** | **130.9 MiB/s** | — |
| Rio 0.5.32 | 274.20 ms | 89.4 MiB/s | 32% |
| Ghostty 1.4.0 | 278.31 ms | 88.0 MiB/s | 33% |
| kitty 0.51.1 | 459.67 ms | 53.3 MiB/s | 59% |
| Apple Terminal 2.15 | 905.85 ms | 27.0 MiB/s | 79% |

#### Response time, CPU and memory

JTerm had the fastest idle cursor reply and used the least CPU time. At **47.4 MiB**, it used less than half as much idle memory as Rio, Ghostty or kitty. Rio had the lowest peak memory use during the test.

| Terminal | Idle cursor reply | App CPU time | Idle memory | Peak memory | After 2 s |
| --- | ---: | ---: | ---: | ---: | ---: |
| **JTerm** | **42.3 µs** | **307.1 ms** | **47.4 MiB** | 120.9 MiB | **72.0 MiB** |
| Rio 0.5.32 | 44.6 µs | 317.8 ms | 95.8 MiB | **107.2 MiB** | 107.2 MiB |
| Ghostty 1.4.0 | 44.7 µs | 676.1 ms | 112.2 MiB | 161.5 MiB | 115.7 MiB |
| kitty 0.51.1 | 237.5 µs | 658.0 ms | 129.7 MiB | 140.3 MiB | 140.3 MiB |
| Apple Terminal 2.15 | 137.6 µs | 1,006.1 ms | 58.8 MiB | 168.7 MiB | 101.7 MiB |

**How we measured.** We timed 21 bursts per session, starting at the first write of each burst and stopping at the terminal’s cursor reply. Throughput is 24.5 MiB divided by the total time in seconds. The test excludes command execution and display latency. CPU time covers the terminal process.

All five apps used a 104 × 29 grid on the same M4 Mac with 24 GB of memory and macOS 26.6.2. Results are medians of four sessions per app except Apple Terminal, which ran once. JTerm ran in a later round than its competitors. Fonts and scrollback limits varied.

[Benchmark data and methodology](Verification.md) · [Run the comparison yourself](#reproduce-the-benchmarks)

## Why JTerm is fast

JTerm reads the next chunk of shell output while it parses the current one. Rust scans 16 bytes at a time with NEON on Apple Silicon and SSE2 on Intel. When a build log scrolls by, JTerm can store entire lines as text and wait to decode them until you need them for scrolling, search or resizing. Find can skip saved rows once a complete search has ruled them out for the same query. Rust copies printable spans directly and skips validated style codes when reading saved text. Rows that may conceal text or require complex glyph handling go through libvterm. History export and Select All share the joined text until the history changes and avoid storing a second copy of each row. Each view retains up to 1,048,576 UTF-16 units in addition to the 1 KiB per-row limit. JTerm always rereads the live screen and the line wrap where it joins the saved text. [Metal draws the visible grid in one call](#inside-jterm).

## Working in JTerm

[Keyboard shortcuts](#shortcuts) · [AppleScript](#applescript) · [How JTerm works](#why-jterm-is-fast)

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
| [Scan printable text](Engine.rs) | Rust checks 16 bytes at once and stops at control bytes, DEL or non-ASCII input. Rust also identifies complete, independent rows for deferred decoding and converts plain history rows directly to UTF-16. |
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

Run `make .build/parser .build/scrollback`, then `.build/parser` and `.build/scrollback` for engine, Find and text timings. See [the paired comparison](Verification.md#reproduce-the-paired-run) for the M4 baseline. For a separate 10 MiB plain-text test, `make bench` compares a reference path against bulk ASCII handling, circular scrolling and batched history.

## Reliability and limits

| Command | Coverage |
| --- | --- |
| `bash Tests/Build.sh` | Clean parallel build, signed app replacement and preservation of the existing bundle on packaging failure |
| `make test` | Native scanner boundaries, wrapping, colors, UTF-8, alternate screen, history and resizing |
| `make sanitize` | AddressSanitizer and UndefinedBehaviorSanitizer across 100 engine lifecycles, 100,000 fragmented inputs and 7,700 resizes |
| `make check-app` | Temporary AppKit windows, inline Find, real shells, AppleScript, profiles, tabs, splits and restoration, with user shell startup files disabled |
| `bash Tests/Leaks.sh` | Standalone engine, change in leaks over 30 window lifecycles and a full test-process scan |

The universal build reported **zero leaked bytes** at engine exit, across 30 window lifecycles and in the full test process with Apple Development signing. Ad hoc builds can still trigger App Intents connection leaks on macOS 26.6.2. See the [leak reports](Verification.md#leak-retest) for the scope of these results.

The [engine tests](Tests.c) compare batched and ordinary parsing cell by cell, including blank lines, cursor controls and repeated characters. The [app test](Tests/AppTests.m) checks Find across styled text, wide characters and combining marks, verifies concealed text stays hidden, and checks the last 3,193 lines of an 8,192-line shell burst in order.

JTerm 0.2 implements a subset of Apple Terminal’s features. The split has a fixed midpoint. Older scrollback retains its original column widths. Complex emoji, input methods, accessibility, keyboard mapping and scripting compatibility have known limits.

## Privacy and storage

Window titles and working directories can persist in local preferences. **Saving terminal text is off by default.** If you enable **Keep plain text on disk**, automatic restoration can save the last 65,536 UTF-16 code units per normal-screen tab, including any secrets printed there. Turning it off removes the saved automatic layout. Named window groups never save terminal text.

The bundled parser has no clipboard access. JTerm 0.2 has no automatic updater and has not undergone an independent security audit.

## Acknowledgments

JTerm includes a modified copy of Paul Evans’s [libvterm 0.3.3](https://launchpad.net/libvterm/trunk/v0.3/+download/libvterm-0.3.3.tar.gz) under its [MIT license](vendor/LICENSE). Local changes cover ASCII runs, scrolling, history storage, control sequence limits and decoder boundaries.

Upstream archive SHA-256

`09156f43dd2128bd347cbeebe50d9a571d32c64e0cf18d211197946aff7226e0`

---

<p align="center">
  <a href="https://github.com/JudeMurphy">Jude Murphy</a> &nbsp; / &nbsp;
  <strong>JTerm</strong> ·
  <a href="https://github.com/JudeMurphy/JBash">JBash</a> ·
  <a href="https://github.com/JudeMurphy/JUtils">JUtils</a>
</p>
