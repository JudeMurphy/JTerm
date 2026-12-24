# JTerm

JTerm is a native macOS terminal tuned for the Apple M4. It uses AppKit, Metal, a modified libvterm parser and an ARM64 assembly scanner. Each window runs a login shell using `/bin/zsh` and your usual startup files.

## Build and launch

The tested configuration is an M4 Mac running macOS 26 with Apple Clang and the macOS 26 SDK. Install Xcode or its Command Line Tools, then run these commands.

```sh
git clone https://github.com/JudeMurphy/JTerm.git
cd JTerm
make
open .build/JTerm.app
```

The build is ad hoc signed. To keep the app, copy `.build/JTerm.app` into your Applications folder. [Verification and limits](Verification.md) covers the comparison with Apple Terminal, the open process-wide leak check and feature gaps.

## Working with JTerm 0.2

| Task | Controls |
| --- | --- |
| Windows and tabs | ⌘N, ⌘T, ⌘W, Control-Tab, Control-Shift-Tab or ⌘1 through ⌘9 |
| Second view of the same shell | ⌘D to split, ⇧⌘D to close the upper pane |
| Command or SSH connection | ⇧⌘N for a new command, ⇧⌘K for an SSH destination |
| Inspector and title | ⌘I to inspect, ⇧⌘I to rename |
| Find | ⌘F, ⌘G for next, ⇧⌘G for previous |
| Select and copy | Drag to select, double-click for a word, triple-click for a line, ⌘C to copy |
| Paste and insert paths | ⌘V or drag files from Finder. Paste asks before sending line breaks. |
| History | Trackpad, ⌘Home, ⌘End, ⌘Page Up, ⌘Page Down or ⌘K to clear |
| Marks | ⌘U to mark a row, ⌘[ and ⌘] to navigate |
| Export or print | ⌘S or ⌘P for the selection or all available text |
| Font | ⌘+, ⌘− or ⌘0 to reset |
| Settings | ⌘, to edit a profile and general settings |
| Command line | Control-C interrupts, Control-D sends EOF, Option-Left and Option-Right move by word |
| Mouse-sensitive programs | Hold Shift while dragging to select text locally |

New windows and tabs inherit the current shell directory by default. A missing directory falls back to your home directory. Use **Profiles** to switch colors, edit a profile or import and export a .terminal file. Import reads text, background, cursor, selection and font settings. Startup commands in imported profiles are ignored. Saving a different name in Settings creates a new default profile.

**Window Groups** saves named layouts for later use. Opening a group adds windows and tabs alongside existing ones. Quit with ⌘Q while windows are open to restore their layout, tabs, titles, split panes, working directories and profiles on next launch. Closing the last window intentionally clears automatic restoration. Each restored tab starts a new login shell. Commands and SSH connections are never replayed. Save work before quitting. The close warning checks the foreground process group and may miss background jobs.

Scrollback defaults to 4,096 rows per shell. Settings can lower it for new sessions. Working directories and window titles can persist locally. Saving terminal text is off by default. If you enable **Keep plain text on disk**, the last 65,536 UTF-16 units per normal-screen tab can be written to local app preferences at quit, including secrets printed to the terminal. Named groups do not save text. Disable this setting to remove the saved automatic layout. The app does not preserve live processes, undo history or environment changes across quits.

## AppleScript

The installed dictionary exposes windows, tabs, titles, busy status, foreground process, working directory, tty, visible text, history and the do script command. This example opens a new shell.

```applescript
tell application "JTerm"
    set sessionTab to do script "pwd"
    return tty of sessionTab
end tell
```

Use `do script "pwd" in front window` to send text and Return to the selected session. This writes directly to the current foreground program. Only grant automation access to trusted apps.

## Checks and benchmarks

1. Run `make` to build and ad hoc sign `.build/JTerm.app`. The bundled Metal shader compiles locally on launch.
2. Run `make test` for core checks, `make sanitize` for engine stress under AddressSanitizer and UndefinedBehaviorSanitizer, and `make check-app` for isolated AppKit tests. The app tests open and close temporary windows and use zsh without user startup files.
3. Run `bash Tests/Leaks.sh` for the standalone engine and the full test app. The script exits nonzero if the full process has leaks, including framework allocations. Compare `.build/leaks-change.log` with `.build/leaks-gui.log`.
4. Run `make bench` for the synthetic parser comparison with bulk ASCII and circular scrolling disabled and enabled. Both builds use the new history storage. These figures exclude PTY and rendering.
5. Run `make .build/throughput`. In a fresh window in each app, change to the checkout and run `.build/throughput` with matching `stty size`. Keep the window in front and avoid typing until it finishes. This fills scrollback and clears the display. The program prints the medians and writes a CSV to the temporary directory. Pass an existing output directory as the first argument to keep the file elsewhere.

## Implementation

AppKit manages windows and input. Each session uses a pseudo-terminal with nonblocking I/O. Core Text rasterizes glyphs on demand into a Metal texture. A single Metal draw composites the grid on updates. The ARM64 NEON scanner in ascii.S processes 16 bytes at a time. Printable runs share a single style and damage rectangle. Full-width upward scrolling rotates the primary screen in memory. Scrollback copies complete rows and defers cell conversion until the rows are read. Windows share one Metal pipeline and queue. The renderer reuses grid buffers after GPU completion.

The vendor directory contains MIT-licensed [libvterm 0.3.3](https://launchpad.net/libvterm/trunk/v0.3/+download/libvterm-0.3.3.tar.gz), including its license. The archive SHA-256 matched the Homebrew formula at build time.

`09156f43dd2128bd347cbeebe50d9a571d32c64e0cf18d211197946aff7226e0`

Local changes add the ASCII and scroll paths, streamline cell copies, bound control sequence arguments, and handle decoder and cell boundaries. The bundled parser has no clipboard access. This personal build is ad hoc signed and has no automatic updates or independent security audit.
