# JTerm 0.2 verification

Tested locally on December 24, 2026 on an Apple M4 with 24 GB of memory and macOS 26.6.2. The installed ARM64 app was checked with codesign and its scripting dictionary was read with sdef.

## JTerm 0.2 and Apple Terminal 2.15

Both apps ran the same [benchmark](Throughput.c) in a fresh 104 × 29 shell on the same Mac. Apple Terminal ran first. Each workload sent 64-byte lines including CRLF, with one warm-up followed by seven timed bursts. The ASCII, ANSI color and mixed UTF-8 bursts contained 2 MiB, 1 MiB and 0.5 MiB respectively. CPU time and physical footprint came from macOS `proc_pid_rusage` for the terminal process. CPU ticks were converted with `mach_timebase_info`.

| Measure | JTerm | Apple Terminal | JTerm difference |
| --- | ---: | ---: | ---: |
| ASCII median | 73.39 MiB/s | 37.30 MiB/s | 1.97× throughput |
| ANSI color median | 41.10 MiB/s | 20.27 MiB/s | 2.03× throughput |
| Mixed UTF-8 median | 23.40 MiB/s | 19.13 MiB/s | 1.22× throughput |
| Total timed output, 24.5 MiB | 509.6 ms | 905.9 ms | 43.7% less time |
| App CPU time, 21 timed bursts | 549.6 ms | 1,006.1 ms | 45.4% less time |
| Cursor query median, 101 samples | 34.6 µs | 137.6 µs | 74.9% lower |
| Cursor query 95th percentile | 82.0 µs | 148.4 µs | 44.7% lower |
| Physical footprint after 1 s idle | 63.7 MiB | 58.8 MiB | 8.3% higher |
| Peak physical footprint | 124.3 MiB | 168.7 MiB | 26.3% lower |
| Physical footprint 2 s after output | 78.0 MiB | 101.7 MiB | 23.3% lower |
| Post-run `leaks` scan | 288 allocations, 14,400 bytes | 61 allocations, 5,600 bytes | 8,800 more bytes flagged |

The clock ran from the first write to a cursor-position reply after each burst. The timed totals exclude warm-ups and pauses. CPU totals include a 100 ms settling interval after each burst and exclude the shell, writer, GPU and WindowServer. The unloaded query test measures a round trip through the pseudo-terminal. The benchmark does not measure when pixels reach the display, shell command speed or startup.

Memory includes all three warm-ups, for 28 MiB of traffic. Both processes reached new lifetime peaks during the run. JTerm held up to 4,096 history rows. Apple Terminal kept its existing settings. Fonts, retained scrollback and graphics buffers can affect the comparison. At 0.5 s, JTerm used 107.7 MiB and Apple Terminal used 58.8 MiB. Both were sampled again one second later for the table, so the idle comparison is sensitive to timing. The leak scans were separate snapshots after the run, with no attribution to specific code or measurement of growth. A lower peak does not establish leak freedom.

## Earlier JTerm versions

The live test ran in a visible 101 × 28 window, with 62 printable ASCII bytes plus CRLF per line. Each set used a warm-up and five measured 2 MiB bursts. The timer stopped at the terminal's cursor-position reply. These results describe output processing on this Mac. They do not measure key-to-pixel latency, the display refresh interval or execution time of shell commands.

| Installed version | Five trials in MiB/s | Median |
| --- | --- | ---: |
| 0.1 | 65.48, 69.89, 68.55, 69.36, 69.66 | 69.36 |
| 0.2 | 168.41, 167.61, 167.72, 172.27, 163.33 | 167.72 |

The measured median rose by a factor of 2.42. A separate set of 101 unloaded cursor query round trips in 0.2 had a median of 28.7 µs and a 95th percentile of 55.1 µs. These earlier measurements used a different session and grid. Only the matched run above is used to compare the two apps.

## Reliability and memory

| Exercise | Observed result |
| --- | --- |
| 43 upstream libvterm test files | No failures. The Perl runner emitted warnings during encoding and mouse tests. |
| 100 engine lifecycles, 100,000 fragmented input sequences and 7,700 resizes | AddressSanitizer and UndefinedBehaviorSanitizer passed. The standalone leaks scan found zero leaked bytes. |
| AppleScript command and returned tab, real PTY, working directory, profile round trip, split and tab restoration | Passed in the isolated app test. |
| Quit and relaunch with two tabs, custom name and a split | Both tabs, active selection, name and split were restored in the preview. |
| 30 window lifecycles after warm-up, including 10 splits | All 30 weak session references cleared. The differential scan found zero new leaks. |
| Full test process with allocation stack logging | The clean JTerm build flagged 285 allocations totaling 18,576 bytes. Three NSXPCConnection cycles originated in App Intents and LinkServices. The full-process leak check failed. |
| Installed process after benchmark, Find and clear | 302 allocations totaling 14,624 bytes flagged. The scan identified XPC cycles and arrays. Allocation stacks were unavailable in this run. Memory footprint at the scan was 56 MiB. |

The logged test process and installed app used different instrumentation. Do not subtract their totals as a measure of growth. No allocation exclusions were used. Zero process-wide leaks has not been established.

## Compatibility limits

The reference is the [Apple Terminal guide](https://support.apple.com/guide/terminal/welcome/mac) and its [shortcut list](https://support.apple.com/guide/terminal/keyboard-shortcuts-trmlshtcts/mac). This release implements a subset. Profile fields, scripting commands, remote connection management, keyboard mapping, input method composition, complex emoji and accessibility differ. Search matches one display row at a time. The split has a fixed midpoint. Old scrollback retains its original column widths. Session restoration starts new shells and optional scrollback is plain text. No live remote connection, print job, long-duration soak or physical key-to-pixel measurement was attempted.
