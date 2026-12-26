# JTerm 0.2 verification

## Universal build on the M4 MacBook Air

The ARM64 and x86_64 executables share a macOS 11.0 deployment target. Both passed architecture and code signature checks. The ARM64 slice ran on a 10-core M4 with 24 GiB, macOS 26.6.2 (25G83), Xcode 26.4 and Rust 1.100.0 on December 25, 2026. No other hardware was exercised.

### Searching similar strings and reading wide rows

[Four alternating pairs](Benchmarks/fragments.csv) compare the current universal build with [e1c6458](https://github.com/JudeMurphy/JTerm/commit/e1c6458) using the same [scrollback harness](Benchmarks/Scrollback.m). Each run starts a fresh process. Times exclude input generation, window drawing and keystrokes. The driver checks selected text after timing. The combined measurement adds the first Find and first history read inside each process before taking the median.

| Median elapsed time | e1c6458 | Current | Speedup |
| --- | ---: | ---: | ---: |
| Find `src/lib.rs` in colored paths | 455.50 µs | 94.95 µs | 4.80× |
| Find `src/lib.rs` in plain paths | 461.05 µs | 97.20 µs | 4.74× |
| Find `error` among near matches | 394.20 µs | 92.45 µs | 4.26× |
| Find `error` in an ordinary ASCII build log | 75.05 µs | 78.20 µs | 0.96× |
| Find `error` after multilingual tests | 582.80 µs | 577.65 µs | 1.01× |
| Find `test failed` in a colored log | 76.40 µs | 82.00 µs | 0.93× |
| Find `❌` after ASCII test output | 76.10 µs | 78.75 µs | 0.97× |
| Find four consecutive markers in multilingual output | 244.00 µs | 254.65 µs | 0.96× |
| Find `needle` and read mixed history | 662.08 µs | 674.90 µs | 0.98× |
| Read colored history | 312.95 µs | 344.20 µs | 0.91× |
| Read Select All at 320 columns | 1,002.95 µs | 434.50 µs | 2.31× |
| Read Select All at 640 columns | 703.25 µs | 656.90 µs | 1.07× |

The path test checks 4,096 saved rows plus the live screen. Every preceding path contains `src/lib_test.rs`. The search for `src/LIB.rs` must select `src/lib.rs` on the final row. The near-match test uses package names that contain all the letters in `error` and the pair `ro`. The ordinary build log lacks those near matches.

For graphic ASCII queries of 4 to 64 bytes, Rust tests a four-byte fragment at 16 offsets per vector. A match split by a style escape stays eligible, as does a row with non-ASCII bytes. The existing Shift-And check handles possible literal matches, with Foundation confirming visible text. Expanded rows use a rolling four-byte window. If few lines would have passed the shorter filter, the additional comparisons can cost more than they save. The ordinary ASCII search took 3.15 µs longer and the first colored history read took 31.25 µs longer in this run.

A 320-column terminal full of short lines can fit into the 1,048,576-unit text budget after trimming. JTerm now estimates their size from encoded byte lengths before caching per-row padding. The actual string length still determines whether to retain it. The UTF-16 staging buffer also reserves room for another complete row, so a 640-column export can append several short lines together.

The [four PTY sessions](Benchmarks/pty-current.csv) measured 145.82–271.06 ms for 24.5 MiB. That range is large. The README compares the median with [separate competitor sessions](Benchmarks/earlier-terminals.csv) on this Mac. Neither Find nor Select All runs in the PTY test.

### Current search checks

The [GUI tests](Tests/AppTests.m) exercise all four-byte fragment offsets in rows of 19 to 65 bytes, including case changes, near matches, split styles and non-ASCII input. They check both expanded and encoded rows, then compare a full 320-column history with an uncached read after feeding 4,200 short rows. They also verify that the short rows need no padded copies.

On the M4, `make test`, `make check-app`, `make sanitize`, `Tests/Build.sh` and `Tests/Leaks.sh` passed. Clippy and rustfmt passed. The C sanitizer run covered 100,000 fragmented writes. The standalone engine, 30-session comparison and full GUI leak scan each found zero leaked bytes. Both app bundles passed signature and architecture checks. Intel execution remains unverified.

### Reproduce the current measurements

```sh
make -j4 all .build/parser .build/scrollback .build/throughput .build/compare
old=$(mktemp -d "$PWD/.build/old.XXXXXX")
git archive e1c6458 | tar -xf - -C "$old"
make -C "$old" -j4 .build/parser .build/scrollback
.build/compare "$old/.build" --engine > .build/fragments.csv
for run in 1 2 3 4; do
    printf '%s,' "$run"
    .build/compare .build --pty
done
```

### Finding paths in command output

[Four alternating pairs](Benchmarks/paths.csv) compare [28eab7c](https://github.com/JudeMurphy/JTerm/commit/28eab7c) (`universal`) with [69b912f](https://github.com/JudeMurphy/JTerm/commit/69b912f) (`previous`). Both builds ran the same [benchmark driver](Benchmarks/Scrollback.m), inputs and compiler settings. Each process loads 5,120 generated search results into a 104 × 29 grid with 4,096 saved rows. Find starts at the oldest retained row and reaches a single matching path on the final screen row. Timing excludes generating output, file system access, keystrokes and drawing. The driver checks the complete selected string after each search.

| In-process median | 69b912f | 28eab7c | Speedup |
| --- | ---: | ---: | ---: |
| Find `src/lib.rs` in colored output | 2,447.05 µs | 489.25 µs | 5.00× |
| Find the same path in plain output | 588.25 µs | 475.35 µs | 1.24× |
| Find `error` among build lines with near matches | 461.45 µs | 391.30 µs | 1.18× |
| Find `error` in an ordinary ASCII build log | 82.00 µs | 84.10 µs | 0.98× |
| Find `error` in multilingual test output | 570.00 µs | 571.45 µs | 1.00× |
| Find `❌` after ASCII test output | 78.35 µs | 85.15 µs | 0.92× |
| Find `needle` and read mixed history | 669.85 µs | 678.88 µs | 0.99× |
| First Select All read at 640 columns | 714.85 µs | 859.60 µs | 0.83× |

`--paths` generates file names, line numbers and Rust snippets for 20 packages. Each package has 256 results from `src/lib_test.rs`. The path is magenta and the line number is green. `--files` draws the same text without colors. Both append `crates/main/src/lib.rs:18:pub fn build() {}` and search for `src/LIB.rs`, checking that Find selected `src/lib.rs` case-insensitively. These are terminal searches of already loaded text. Neither workload runs a repository search tool.

The Rust Shift-And filter keeps a 1 KiB table per active search on the stack. It tracks overlapping prefixes as it reads an encoded row, skipping color changes and preserving the existing fallback for Unicode. Foundation confirms the final match against visible text. The gain depends on how often unrelated rows contain the same letters and adjacent pair as the query.

The ordinary ASCII and symbol searches were slower, as was the 640-column extraction. That extraction does not invoke Find. The CSV includes all runs. Ratios use unrounded medians. The combined mixed-log result takes the median of each process’s sum of `first_find_ms` and `first_history_ms`.

The [four PTY sessions](Benchmarks/pty-paths.csv) ran separately from the in-process tests on 28eab7c.

### Search checks for 28eab7c

The GUI tests place matching and mismatching ASCII tokens of lengths 3 through 64 at every offset that fits an 81-byte row. They insert color sequences at every boundary of sample paths and identifiers, including overlapping prefixes and a 64-byte query. They also exercise malformed control sequences, spaces, longer queries and Unicode fallback. In a saved build log, Find skips a similarly named test file and a concealed path, then selects the correct path across a color change.

On the M4, `make test`, `make check-app`, `make sanitize`, `Tests/Build.sh` and `Tests/Leaks.sh` passed. Both Rust files passed rustfmt and Clippy with warnings denied. The C sanitizer test covered 100,000 fragmented writes. The engine, 30-session comparison and full GUI leak scans each reported zero leaked bytes. Both native slices passed packaging and signature checks. Intel execution and older macOS versions remain unverified.

### Reproduce the measurements for 28eab7c

```sh
make -j4 all .build/parser .build/scrollback .build/throughput .build/compare
old=$(mktemp -d "$PWD/.build/old.XXXXXX")
git archive 69b912f | tar -xf - -C "$old"
cp Benchmarks/Scrollback.m "$old/Benchmarks/"
make -C "$old" -j4 .build/parser .build/scrollback
.build/compare "$old/.build" --engine > .build/paths.csv
for run in 1 2 3 4; do
    printf '%s,' "$run"
    .build/compare .build --pty
done
```

### Finding words in build and test logs

[Four alternating pairs](Benchmarks/letters.csv) compare 654d927 (`universal`) with [65d434c](https://github.com/JudeMurphy/JTerm/commit/65d434c) (`previous`). Both builds used the same benchmark driver, compiler settings and inputs. Each process loads 5,120 rows into a 104 × 29 terminal with 4,096 saved lines. Search times exclude generating the log, painting the screen and sending keystrokes. The driver verifies the selected text after each timed search.

| In-process median | 65d434c | 654d927 | Speedup |
| --- | ---: | ---: | ---: |
| Find `error` in an ASCII build log | 82.00 µs | 80.05 µs | 1.02× |
| Find `error` with near matches on every build line | 2,225.60 µs | 462.80 µs | 4.81× |
| Find `error` in multilingual test output | 2,783.75 µs | 586.65 µs | 4.75× |
| Find `test failed` in colored ASCII output | 83.75 µs | 80.35 µs | 1.04× |
| Visit eight failures forward and back in a mixed log | 1,313.38 µs | 294.13 µs | 4.47× |
| Find `needle` in a mixed log | 1,318.94 µs | 279.44 µs | 4.72× |
| Read that history immediately after Find | 250.31 µs | 420.23 µs | 0.60× |
| Find `needle` and read that history, combined | 1,569.25 µs | 695.38 µs | 2.26× |

The first history read after Find was slower. Search now skips rows it can rule out before converting their text to UTF-16. A later history request must do that work. The combined row takes the median of each process’s sum of `first_find_ms` and `first_history_ms`. All ratios use unrounded values. Small differences can reflect run-to-run variation.

`--build` lists numbered `core_utils` packages. `--progress` uses `profiles` packages, so every name contains both `ro` and all the letters in `error`. `--status` uses a colored `PASS` label, a check mark and Japanese path text. Each mode adds one final `ERROR` and searches from the oldest saved row. The multilingual test and the near matches exercise different filters. Foundation confirms all successful searches.

[Four PTY sessions](Benchmarks/pty-letters.csv) ran separately on 654d927.

### Search checks on 654d927

The GUI tests compare the Rust filters with Foundation’s case-insensitive search, canonical decomposition and case folding. For each scalar in the ranges handled by the new filter, every possible ASCII letter in its normalized forms must remain eligible. Cases include sharp s, long s, ligatures, Kelvin signs, composed accents, combining marks, color changes and malformed UTF-8. Other tests place matches differing only in case at every offset that fits in an 81-byte row, for lengths 3 through 32. The GUI checks that Find passes a near match, selects two real hits in order and wraps to the first.

On the M4, `make test`, `make check-app`, `make sanitize`, `Tests/Build.sh` and `Tests/Leaks.sh` passed. Both Rust sources passed rustfmt and Clippy with warnings denied. The C sanitizer test covered 100,000 fragmented writes. The engine, 30-session comparison and full GUI leak scans each reported zero leaked bytes. Packaging and code signatures passed for both architectures. Intel execution and older versions of Foundation remain unverified.

### Reproduce the earlier word searches

Start from 654d927 for the earlier benchmark and its driver.

```sh
make -j4 all .build/parser .build/scrollback .build/throughput .build/compare
old=$(mktemp -d "$PWD/.build/old.XXXXXX")
git archive 65d434c | tar -xf - -C "$old"
cp Benchmarks/Scrollback.m "$old/Benchmarks/"
make -C "$old" -j4 .build/parser .build/scrollback
.build/compare "$old/.build" --engine > .build/letters.csv
for run in 1 2 3 4; do
    printf '%s,' "$run"
    .build/compare .build --pty
done
```

### Earlier symbol searches in multilingual logs

[Four alternating pairs](Benchmarks/symbols.csv) compare 65d434c (`universal`) with [4c267f2](https://github.com/JudeMurphy/JTerm/commit/4c267f2) (`previous`). Both builds ran the same benchmark source, input and compiler settings. The [four PTY sessions](Benchmarks/pty-symbols.csv) ran separately on 65d434c.

| In-process median | 4c267f2 | 65d434c | Speedup |
| --- | ---: | ---: | ---: |
| First Find for `❌` after multilingual tests | 8,700.25 µs | 90.45 µs | 96.19× |
| Four different searches in that log, total | 35,461.25 µs | 278.60 µs | 127.28× |
| First Find for `❌` after ASCII tests | 86.25 µs | 90.10 µs | 0.96× |
| First Find for `error` in a build log | 85.45 µs | 90.80 µs | 0.94× |

The two ASCII workloads were slower. The CSV also includes parsing, navigation and extraction. Ratios use the unrounded median of four processes per build. These are in-process searches. They exclude drawing, the PTY, keyboard input and the time to generate the log.

`--symbols` feeds 5,120 numbered, 64-byte rows with a check mark, colored `PASS` label and Japanese path text into a 104 × 29 grid. The final line contains the only `❌`. `--changes` uses the same passing rows, then puts `❌`, `⚠`, `🛑` and `🚨` on the last line. Each search starts from the oldest retained row with a different query. The driver sums the four calls and checks the selected text after each timed interval.

For selected symbols that retain their identity under case folding and canonical decomposition, a UTF-8 row must contain the symbol’s final byte. An unrelated character can share that byte. JTerm checks the resulting UTF-16 text and lets Foundation confirm the complete match. Gains depend on how often other characters pass these filters. Queries beginning with kana, Han or Hangul keep the broader non-ASCII check.

### Search checks on 65d434c

The app test exercises all 2,417 exact probes in libvterm cells. It places a zero-width joiner before each symbol and a variation selector after it, then checks the saved glyph and the candidate filter. Each symbol stays unchanged under Foundation case folding and canonical decomposition. The test also checks every other Unicode scalar for a mapping into those symbols. The GUI checks include hidden markers, a joined emoji sequence, two scalars sharing a low surrogate and multiple queries in the same session.

On this M4, `make test`, `make check-app`, `make sanitize`, `Tests/Build.sh` and `Tests/Leaks.sh` passed. Both Rust sources passed rustfmt and Clippy with warnings denied. The C sanitizer test covered 100,000 fragmented writes. The engine, 30-session comparison and full GUI leak scans each reported zero leaked bytes. Packaging and code signatures passed for both architectures. Intel execution remains unverified.

### Reproduce the earlier symbol measurements

Start from 65d434c for the earlier benchmark and its driver.

```sh
make -j4 all .build/parser .build/scrollback .build/throughput .build/compare
old=$(mktemp -d "$PWD/.build/old.XXXXXX")
git archive 4c267f2 | tar -xf - -C "$old"
cp Benchmarks/Scrollback.m "$old/Benchmarks/"
make -C "$old" -j4 .build/parser .build/scrollback
.build/compare "$old/.build" --engine > .build/symbols.csv
for run in 1 2 3 4; do
    printf '%s,' "$run"
    .build/compare .build --pty
done
```

### Earlier visible text, selection and filename measurements

[Four alternating pairs](Benchmarks/viewport.csv) compare 4c267f2 (`universal`) with [5550621](https://github.com/JudeMurphy/JTerm/commit/5550621) (`previous`) using the same [scrollback benchmark](Benchmarks/Scrollback.m) in both checkouts. Each process receives 5,120 rows, retaining 4,096 saved rows and a 104 × 29 screen for the tests below. [Four PTY sessions](Benchmarks/pty-viewport.csv) ran separately on 4c267f2.

| In-process median | 5550621 | 4c267f2 | Speedup |
| --- | ---: | ---: | ---: |
| First visible screen read | 8.521 µs | 8.125 µs | 1.05× |
| Repeat with unchanged output | 2.680 µs | 0.023 µs | 116.5× |
| Read the screen after an edit | 2.781 µs | 2.875 µs | 0.97× |
| First read across 1,024 selected rows | 167.104 µs | 123.792 µs | 1.35× |
| Repeat with the same range and output | 29.364 µs | 0.01625 µs | 1,807× |
| First Select All read with decomposed filenames | 2,236.50 µs | 426.95 µs | 5.24× |
| Repeat that read after an edit | 8.925 µs | 9.000 µs | 0.99× |

Ratios use unrounded medians. The large repeat gains measure the cost of retrieving an immutable string that is already available in the process. They exclude copying to another process, AppleScript transport, clipboard transfer, drawing and file I/O. Both edited reads were slightly slower. The CSV preserves every measured task, including ties and regressions.

`--viewport` calls the visible text getter shared by accessibility and AppleScript `contents`. `--live` uses the same grid and appends one character before each repeat. `--section` selects from column 6 of the 1,024th most recent saved row to column 16, exclusive, of the newest saved row. Each of these tests checks the returned text after timing against a separate extraction. Unchanged samples average 32 calls per interval to reduce clock quantization. Each process records the first call and the median of ten further samples. The table reports medians across four processes per build.

`--decomposed` reads a colored passing-test log with three combining acute accents in each filename. The benchmark builds a reference string independently and checks the entire result. Each repeated read follows a new character of output. The Rust path handles single zero-width marks directly following ASCII in unpadded extracts. It defers split styles, additional marks and padded Find rows to libvterm.

### Checks on 4c267f2

`make test`, `make check-app`, `make sanitize`, `Tests/Build.sh` and `Tests/Leaks.sh` passed on the M4. Both Rust files passed rustfmt and Clippy with warnings denied. The C sanitizer test covered 100,000 fragmented writes. The engine, 30-session comparison and full GUI leak scans each reported zero leaked bytes. Both slices passed packaging and signature checks. Intel execution remains unverified.

The app tests checked the visible text after scrolling, live edits, split-view changes, alternate screens and resets. They compared partial selections against separate extractions and checked eviction when retained strings reached the shared budget. For every mark libvterm classifies as combining, the test placed it between ASCII letters. Every accepted direct conversion matched libvterm’s UTF-16 output, and a short buffer retained its guard value.

### Reproduce the earlier visible text measurements

Start from 4c267f2 for the earlier benchmark and its driver.

```sh
make -j4 all .build/parser .build/scrollback .build/throughput .build/compare
old=$(mktemp -d "$PWD/.build/old.XXXXXX")
git archive 5550621 | tar -xf - -C "$old"
cp Benchmarks/Scrollback.m "$old/Benchmarks/"
make -C "$old" -j4 .build/parser .build/scrollback
.build/compare "$old/.build" --engine > .build/viewport.csv
for run in 1 2 3 4; do
    printf '%s,' "$run"
    .build/compare .build --pty
done
```

### Earlier Find and navigation measurements

[Four alternating pairs](Benchmarks/navigation.csv) compare 5550621 (`universal`) with [ff1fbf0](https://github.com/JudeMurphy/JTerm/commit/ff1fbf0) (`previous`). Both builds used the same [benchmark source](Benchmarks/Scrollback.m), compiler settings and data. Each workload ran in a fresh process at 104 × 29 unless marked wide. The [four PTY sessions](Benchmarks/pty-navigation.csv) ran separately.

| In-process median | ff1fbf0 | 5550621 | Speedup |
| --- | ---: | ---: | ---: |
| First Find for `❌` after passing tests | 8,877.30 µs | 78.55 µs | 113.0× |
| First Find for `needle` in a mixed log | 1,265.63 µs | 1,342.90 µs | 0.94× |
| Repeat that search from the start | 10.389 µs | 0.07675 µs | 135.4× |
| First pass through eight failures and back | 1,276.29 µs | 1,275.54 µs | 1.00× |
| Repeat the same 16 navigation steps | 34.480 µs | 0.70875 µs | 48.6× |
| Read mixed history after Find, first call | 234.73 µs | 255.83 µs | 0.92× |

Ratios use unrounded medians. The first mixed-log search and subsequent first read were slower. The first navigation pass was effectively tied. The PTY session median was 239.48 ms, up from 215.60 ms in a separate round. The session ranges overlap. These runs do not isolate a change in PTY throughput.

`--marker` searches for one visible failure symbol after 5,120 colored passing-test rows. Rust can exclude the saved ASCII rows before creating strings. It checks only the first query scalar and only for selected East Asian scripts and symbols. Any non-ASCII row remains eligible. Foundation confirms new matches.

`--navigate` places one colored `FAILED` label every 512 lines in a multilingual log. Eight such labels remain in the ring. Each timed pass performs eight forward searches and eight backward searches. The driver checks every selected column, row and string after timing. The first pass builds the search history. Subsequent passes reuse observed steps while the output and query stay unchanged.

Each process records a first time and, where applicable, the median of ten further samples. For mixed-log Find and history, each repeated sample averages 32 calls to reduce clock quantization. Each Find starts by clearing the selection and returning to the live prompt, inside the timer. Read timings exclude AppleScript, drawing and the clipboard. The README reports medians across four processes. All workloads and paired controls are in the CSV.

### Checks on 5550621

The ARM64 run passed `make test`, `make check-app`, `make sanitize`, `Tests/Build.sh` and `Tests/Leaks.sh`. Both Rust files passed rustfmt and Clippy with warnings denied. The C sanitizer test completed 100,000 fragmented writes. The engine exit scan, 30-session comparison and GUI scan each found zero leaked bytes. Both architecture slices passed packaging and signature checks. Intel execution remains unverified.

The app test compared each scalar covered by the new filter with Foundation’s case folding, canonical decomposition and case-insensitive search of printable ASCII. It also tested the fallback for Kelvin sign, long s, sharp s, ligatures, combining accents, variation selectors and malformed encoded input. Search tests covered overlapping hits, partial selections, both directions, eviction after 32 steps, both panes, changed output, resets, alternate screens, query changes, resizing and history rollover.

### Reproduce the Find and navigation measurements

Start from 5550621 for the earlier benchmark and its driver.

```sh
make -j4 all .build/parser .build/scrollback .build/throughput .build/compare
old=$(mktemp -d "$PWD/.build/old.XXXXXX")
git archive ff1fbf0 | tar -xf - -C "$old"
cp Benchmarks/Scrollback.m "$old/Benchmarks/"
make -C "$old" -j4 .build/parser .build/scrollback
.build/compare "$old/.build" --engine > .build/navigation.csv
for run in 1 2 3 4; do
    printf '%s,' "$run"
    .build/compare .build --pty
done
```

### Earlier search and history measurements

[Four alternating pairs](Benchmarks/search.csv) compare ff1fbf0 (`universal`) with [6b56521](https://github.com/JudeMurphy/JTerm/commit/6b56521) (`previous`) using the same benchmark source and compiler settings. The [four PTY sessions](Benchmarks/pty-search.csv) ran separately on ff1fbf0.

The first mixed-log history read follows Find. Each repeat times 32 consecutive reads of unchanged output and reports elapsed time per call. This batches short intervals to reduce clock quantization. The benchmark checks the final string of each batch against a separate extraction after timing. These are in-process calls. A client requesting the string over AppleScript also pays for serialization and transport. The other repeat tests retain one call per interval. Every Select All repeat includes a new character on the screen before timing starts.

`--build` searches for `error` at the end of a build log with numbered package names and versions. `--emoji` checks a colored test log with two supplementary Unicode symbols per row. Both use 5,120 rows on a 104 × 29 grid. The other modes follow the workloads described below.

| In-process median | 6b56521 | ff1fbf0 | Speedup |
| --- | ---: | ---: | ---: |
| Read mixed history after Find, first call | 263.33 µs | 263.25 µs | 1.00× |
| Read the same unchanged history again | 9.661 µs | 0.017 µs | 568× |
| Find `error` in build output | 2.214 ms | 0.081 ms | 27.44× |
| Find `test failed` in colored output | 0.346 ms | 0.080 ms | 4.31× |
| Select All and read a colored emoji log | 3.190 ms | 0.375 ms | 8.52× |
| Find `needle` in a mixed log | 1.271 ms | 1.287 ms | 0.99× |
| Parse the 128-byte RGB rows | 0.570 ms | 0.597 ms | 0.95× |

Ratios use unrounded medians. The largest gain comes from returning an immutable snapshot of 224,224 UTF-16 units. Every new input chunk invalidates that snapshot. The first read after Find was essentially tied, and individual mixed-log searches and some styled-log measurements were slower. The CSV includes every timed workload and both builds.

### Checks on ff1fbf0

`make test`, `make check-app`, `make sanitize`, `Tests/Build.sh` and `Tests/Leaks.sh` passed on this Mac. Both Rust files passed rustfmt and Clippy with warnings denied. The sanitizer run covered the C engine and 100,000 fragmented writes with the optimized Rust library linked in. The engine exit scan, 30-session comparison and final GUI scan each reported zero leaked bytes. The packaging test checked both slices and verified that failed rebuilds preserved the prior bundle.

The app tests checked edits in place, screen resets, alternate screens and both panes before a view notification arrived. They also checked that a large saved prefix prevented snapshot retention, and covered ANSI splits across vector boundaries, hidden cells, Unicode, padding, resizes and scrolling through a full ring.

### Reproduce the search and history measurements

Start from ff1fbf0 for the earlier benchmark and its driver.

```sh
make -j4 all .build/parser .build/scrollback .build/throughput .build/compare
old=$(mktemp -d "$PWD/.build/old.XXXXXX")
git archive 6b56521 | tar -xf - -C "$old"
cp Benchmarks/Scrollback.m "$old/Benchmarks/"
make -C "$old" -j4 .build/parser .build/scrollback
.build/compare "$old/.build" --engine > .build/search.csv
for run in 1 2 3 4; do
    printf '%s,' "$run"
    .build/compare .build --pty
done
```

### Earlier universal measurements

[Eight session measurements](Benchmarks/styles.csv) compare the earlier universal build with [fb7c84b](https://github.com/JudeMurphy/JTerm/commit/fb7c84b). The [selection tests](Benchmarks/selection.csv), [colored log comparison](Benchmarks/colored.csv), [previous scrollback comparison](Benchmarks/history.csv) and [first universal comparison](Benchmarks/universal.csv) use older baselines. The [Rust driver](Benchmarks/compare.rs) preserves the paired run order and CSV columns used for these measurements. It signs temporary copies under a separate bundle identifier and points the login shell at a private setup file. The original bundles and login files stay in place. Each session must finish all 21 bursts at 104 × 29 with 24.5 MiB written, or the driver fails.

The in-memory tests launch fresh processes for each measurement. Parser timing is the sum of the three averages over ten repetitions after warming the parser. Find searches 4,096 saved rows followed by the screen for one case-insensitive hit on the last row. Text extraction immediately follows Find. The first extraction can benefit from rows visited by Find. Repeat columns are medians of the next ten calls per process. The README takes the median of the four process results for each build. Cursor columns are the median and p95 of 101 idle round trips within each session.

A separate fresh process reads a colored log before any Find call. Each row has a five-digit index, a bold green PASS label and plain text. The benchmark compares the full extracted string with the expected text after stopping the timer. Both builds use the same [scrollback driver](Benchmarks/Scrollback.m). The copy step below updates only the benchmark in the older checkout.

Two more processes use the colored grid. One searches for `test failed` on the last line after many `PASS test` lines. The other selects all rows, reads the text, then appends one live character before each of ten further reads. Each extraction must exactly match the independently generated reference. Only string extraction is timed.

Four more processes exercise `--rgb`, `--styled`, `--wide` and `--ultrawide`. All use 20 blocks of 256 rows. The first two use 24-bit foreground color and indexed background color at 104 columns, with 64 and 128 bytes per row including CRLF. The 128-byte input has fewer than 104 visible cells. The other two use the original 64-byte colored workload with 320 and 640 columns. The latter is a stress test above the 512-column row cache limit. Feed times sum 20 calls to `terminalFeed`, excluding input generation. First and repeat times measure selection extraction, with each result checked in full after timing. Each mode retains 4,096 rows plus the live screen.

The CPU column subtracts the terminal process’s cumulative CPU time before the first burst from its final sample. It includes warm-up bursts, timed bursts, drawing and the final pause. Peak bytes come from the lifetime peak physical footprint reported by macOS. Each terminal ran in its own process. If macOS denies process accounting, the driver warns and leaves those fields blank. All eight sessions here returned both measurements.

### Reproduce the paired run

For the older comparison, start from `6b56521` to use the original single-read driver. Install both Rust targets as described in the [README](docs/guide.md#build-and-run).

```sh
make -j4 all .build/parser .build/scrollback .build/throughput .build/compare
old=$(mktemp -d "$PWD/.build/old.XXXXXX")
git archive fb7c84b | tar -xf - -C "$old"
cp Benchmarks/Scrollback.m "$old/Benchmarks/"
make -C "$old" -j4 all .build/parser .build/scrollback
.build/compare "$old/.build" --color --workflows --styles > .build/comparison.csv
```

### PTY read experiments

We repeated the PTY portion separately. To collect a single PTY row, use `.build/compare BUILD_DIR --pty`. Each of the four [three-way trials](Benchmarks/pty-repeat.csv) started fresh sessions of fb7c84b (`previous`), this build (`current`) and an experimental reader (`pooled`), in the order shown in the CSV. This follow-up is separate from the main comparison above.

| Median | fb7c84b | Current | Experimental |
| --- | ---: | ---: | ---: |
| 24.5 MiB through PTY | 235.64 ms | 237.79 ms | 297.34 ms |
| Cursor reply | 68.02 µs | 68.04 µs | 65.98 µs |
| Terminal CPU | 399.02 ms | 400.55 ms | 459.19 ms |

The experimental reader reused four lazily allocated 64 KiB buffers in FIFO order and dispatched reads under 1 KiB immediately. It lost three of four bulk transfers to the current build, used 15% more CPU and could retain an extra 256 KiB per tab. We kept the existing reader.


The [buffer trials](Benchmarks/read-sizes.csv) kept the queue at 256 KiB on 0d0f00c. A 128 KiB read lost all four pairs, taking 269.53 ms against 196.05 ms. A 32 KiB read won two pairs, with medians of 230.01 ms and 256.84 ms. JTerm keeps four slots of 64 KiB.

To repeat those trials, make two additional archives of 0d0f00c. In `Session.m` change the 65,536-byte buffer and four semaphore slots to 32,768 and eight, or 131,072 and two. For the larger size, also increase the 1,025-entry offset arrays to 2,049 in both `Engine.rs` and `Terminal.c`. Build each variant with `make -j4 all` and use the alternating loop below with the original 64 KiB build as the control and those directories as the variants.

The [additional PTY samples](Benchmarks/read-waits.csv) compare two changes to the read loop with the same build at the default 24 retries. Each comparison has its own four alternating pairs. The first removes retries on a temporarily empty PTY. The second allows 48 retries. Only bulk reads ending at a 1 KiB boundary are eligible. Each retry uses a short processor pause.

With retries disabled, median output time rose from 211.16 to 466.40 ms and CPU time rose from 371.13 to 959.20 ms. Raising the limit to 48 lowered median output time from 200.75 to 196.06 ms, but the higher limit lost three of four pairs. The shipped limit remains 24.

To repeat these trials without touching the checkout’s source, first build the current app and throughput probe as above. The zero setting is equivalent to removing the retry loop. Run from the repository root.

```sh
dir=$(mktemp -d "$PWD/.build/waits.XXXXXX")
for n in 0 48; do
    mkdir "$dir/$n"
    git archive HEAD | tar -xf - -C "$dir/$n"
    sed "s/++retries <= 24/++retries <= $n/" Session.m > "$dir/$n/Session.m"
    make -C "$dir/$n" -j4 all
done
(
    set -e
    echo trial,pair,retries,pty_ms,cursor_ms,p95_ms,burst_cpu_ms,peak_bytes
    for trial in 0 48; do
        for pair in 1 2 3 4; do
            set -- 24 "$trial"
            if [ "$((pair % 2))" = 0 ]; then set -- "$trial" 24; fi
            for n do
                build="$dir/$n/.build"
                if [ "$n" = 24 ]; then build=.build; fi
                row=$(.build/compare "$build" --pty)
                printf '%s,%s,%s,%s\n' "$trial" "$pair" "$n" "$row"
            done
        done
    done
) > "$dir/read-waits.csv"
```

### Earlier universal checks

The clean package test rebuilt and signed both architectures, then verified that packaging failures left the previous bundle intact. The engine and AppKit tests covered row replay, tabs, restoration, a full turn of the history ring, changing widths and 30 close cycles. They also checked repeated extraction after live text edits, a match moving into saved history, alternate screen transitions and clearing the ring. A direct row-by-row read checked full and partial selections independently of the joined history. Tests checked letter case, padding, ANSI styling and the Unicode fallback in the Rust search filter. The direct text test compared accepted rows with libvterm’s UTF-16 output, including colored lines. The test also forced decoder fallback for plain and zero-padded concealment codes and compared 320- and 640-column history with uncached reads. The engine tests compared colored rows on both sides of a wrap boundary against libvterm, with a split reset. The sanitizer run instrumented the C engine and stress driver, with the optimized Rust library linked in. With Apple Development signing, the engine exit scan, 30-window lifecycle comparison and full GUI process scan each reported zero leaked bytes. The installed app was left untouched. A separate temporary JTerm session launched the universal JBash build on a real PTY. JUtils counted seven matching Info.plist lines, and a batch of sed, awk and sort commands returned the expected bytes.

---

**Archive of earlier ARM64 builds.** The following measurements, signing details and instructions using `ascii.S` refer to earlier revisions. The current scanner lives in [Engine.rs](Engine.rs).

Tested locally on December 24, 2026 on an Apple M4 with 24 GB of memory and macOS 26.6.2. The installed ARM64 app was checked with codesign and its scripting dictionary was read with sdef.

## Scrollback and separated logs

On the same M4, these local builds were compared against `8dfb037` at 104 × 29. **The gains depend on the workload.** Find skips ASCII rows that cannot contain the first query character. Text extraction reads each row directly and appends its UTF-16 text in one operation. The parser can now batch blank separators and resume batching after a complex line.

| Median elapsed time | 8dfb037 | Local build | Speedup |
| --- | ---: | ---: | ---: |
| Find the last row in a full history | 20.49 ms | 1.95 ms | 10.5× |
| Extract all history and screen text | 26.84 ms | 1.57 ms | 17.1× |
| Colored log with blank lines, 20.2 MiB through the PTY | 214.63 ms | 56.65 ms | 3.79× |
| Standard 21 bursts, 24.5 MiB through the PTY | 273.05 ms | 270.80 ms | 1.01× |
| Standard parser-only workload | 21.73 ms | 22.81 ms | 0.95× |

[Scrollback.m](Benchmarks/Scrollback.m) fills 4,096 history rows plus the screen with numbered ASCII, colored and UTF-8 lines. It times a case-insensitive search for `needle` with a single match at the end, then reads the entire text. It excludes window drawing, disk I/O and the clipboard. The query, frequency of candidate rows and amount of Unicode affect search time. Each process discards run zero and takes the median of ten runs. The table uses the median of four processes per build, alternating old → new → new → old twice. Run the same benchmark source in both checkouts.

```sh
mkdir -p .build
/usr/bin/clang -arch arm64 -mcpu=apple-m4 -O3 -flto -fstack-protector-strong \
  -I. -Ivendor/include -Ivendor/src -fobjc-arc Terminal.c vendor/src/*.c ascii.S \
  Profiles.m Session.m Renderer.m Benchmarks/Scrollback.m -framework Cocoa \
  -framework Metal -framework QuartzCore -framework CoreText -o .build/scrollback
.build/scrollback
```

The separated log used a continuous burst from first write through the cursor reply. Each of 512 writes contained 1,024 rows, numbered from 0. Every eighth row was just CRLF. The remaining rows used the C format `"%04d \033[32mPASS\033[0m tests/日本/sample_%d.c\r\n"` with the row number in both fields. Two sessions per build each ran one warm-up and four measured bursts, in old → new → new → old order. The table reports the median over eight timed bursts per build.

The unmodified [Throughput.c](Throughput.c) test used four completed sessions per build in the same order as the scrollback test. One original-build session failed to receive its initial cursor reply and was retried. Session totals were 272.36, 290.23, 250.93 and 273.74 ms before, and 270.19, 227.40, 271.40 and 313.49 ms after. The difference is within the run-to-run variation. Median idle cursor reply rose from 55.9 to 69.1 µs and app CPU time from 422.1 to 430.3 ms. The earlier five-terminal results below came from a separate round.

## Output optimization

**The live app processed the mixed workload 2.73× faster.** The 5× goal would require 102.3 ms on this test. The previous build was [09fac43](https://github.com/JudeMurphy/JTerm/commit/09fac43270e3acff3136c1536b6841c9476064f9). Both Apple Development builds ran the same unmodified [Throughput.c](Throughput.c) executable in fresh 104 × 29 sessions on the M4, with the same settings and temporary shell startup file. The order was old → new → new → old, repeated twice. Each session used the 21 timed bursts and three warm-ups described below.

| Measurement | Previous | Optimized |
| --- | ---: | ---: |
| Four session totals in ms | 512.35, 510.21, 516.31, 504.39 | 187.17, 187.15, 191.93, 185.84 |
| Median total, 24.5 MiB | 511.28 ms | 187.16 ms |
| Median ASCII burst, 2 MiB | 27.13 ms | 13.71 ms |
| Median ANSI color burst, 1 MiB | 24.99 ms | 8.13 ms |
| Median UTF-8 burst, 512 KiB | 21.19 ms | 5.04 ms |
| App CPU time | 547.0 ms | 307.1 ms |
| Idle / peak / two seconds later | 47.3 / 123.0 / 74.8 MiB | 47.4 / 120.9 / 72.0 MiB |
| Idle cursor reply, median / p95 | 35.0 / 66.7 µs | 42.3 / 56.2 µs |

The reader now overlaps pseudo-terminal transfers with parsing. The median idle cursor round trip rose by 7.3 µs. The renderer still uses the existing Metal pipeline. A separate continuous test sent all 24.5 MiB with one cursor query at the end. Seven consecutive groups each contained 2 MiB of ASCII, 1 MiB of color and 512 KiB of UTF-8. After one warm-up per session, the median across eight trials per build fell from 196.53 to 65.06 ms (3.02×). This test has fewer synchronization points than the 21-burst test.

### Parser only

The [parser benchmark](Benchmarks/Parser.c) feeds the same three patterns directly into a 104 × 29 engine in 16 KiB blocks. Each pattern gets a 512 KiB warm-up and ten repetitions, averaged. Four runs per build gave median totals of **134.80 ms and 21.27 ms (6.34×)**. This isolates text processing from PTY transfers, the window, GPU work and cursor replies.

Run the following from the checkout. Use the same benchmark source with the previous revision to compare versions.

```sh
mkdir -p .build
/usr/bin/clang -arch arm64 -mcpu=apple-m4 -O3 -flto -fstack-protector-strong \
  -I. -Ivendor/include -Ivendor/src Terminal.c vendor/src/*.c ascii.S \
  Benchmarks/Parser.c -o .build/parser-bench
.build/parser-bench
```

The optimization passed cell-by-cell comparisons against ordinary parsing across 7,200 generated rows, including ANSI styling, Unicode, alternate screens, scrolling regions and resizing. The app test checked the last 3,193 numbered lines of an 8,192-line PTY burst in order and closed six of 30 sessions during continuous output. The sanitizer runs and all 43 upstream test files passed with the same Perl runner warnings described below. The engine, 30-window comparison, full test app and installed app after the live benchmark each reported zero leaked bytes.

## Five-terminal comparison

These measurements predate the output optimization. The other terminal apps were not rerun during the paired JTerm test.

The [guide](docs/guide.md#performance) reports medians across sessions. The [archived session totals](Benchmarks/earlier-terminals.csv) were recalculated from the original local CSVs. The newer attempt to start kitty and Ghostty stopped at macOS launch confirmation before either produced data. The first column of timings includes the original Apple Terminal and JTerm runs. Rio, kitty and Ghostty each ran once, then the four third-party apps ran three more times in varying order. Apple Terminal’s one session serves as a reference. Every result used a fresh 104 × 29 grid on the same M4 Mac.

### All session totals in milliseconds

| Terminal | First | Second | Third | Fourth | Median |
| --- | ---: | ---: | ---: | ---: | ---: |
| Rio 0.5.32 | 257.53 | 282.21 | 312.22 | 266.19 | 274.20 |
| Ghostty 1.4.0 | 276.89 | 279.73 | 273.64 | 280.42 | 278.31 |
| kitty 0.51.1 | 431.18 | 459.44 | 465.57 | 459.89 | 459.67 |
| JTerm 0.2 | 509.60 | 548.85 | 616.48 | 539.69 | 544.27 |
| Apple Terminal 2.15 | 905.85 | — | — | — | 905.85 |

Each total is the sum of 21 measured write-to-reply intervals for 401,408 lines. Each line contains 64 bytes including CRLF. Per session the test sends seven 2 MiB ASCII bursts, seven 1 MiB ANSI color bursts and seven 512 KiB mixed UTF-8 bursts. One additional warm-up per workload brings the actual traffic to 28 MiB. The timer excludes those warm-ups, the idle query test and pauses.

### Median burst times and session totals

| Terminal | Sessions | ASCII 2 MiB | ANSI color 1 MiB | UTF-8 512 KiB | Total 24.5 MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| Rio 0.5.32 | 4 | 17.98 ms | 11.04 ms | 12.16 ms | **274.2 ms** |
| Ghostty 1.4.0 | 4 | 20.31 ms | 12.87 ms | 6.94 ms | **278.3 ms** |
| kitty 0.51.1 | 4 | 30.57 ms | 23.07 ms | 12.07 ms | **459.7 ms** |
| JTerm 0.2 | 4 | 32.20 ms | 29.52 ms | 23.42 ms | **544.3 ms** |
| Apple Terminal 2.15 | 1 | 53.63 ms | 49.33 ms | 26.14 ms | **905.9 ms** |

For each workload, take the median of seven times within a session, then the median across sessions. Calculate the session totals separately from all 21 raw times. The median total will generally differ from seven times the sum of the three displayed medians. Calculations use unrounded measurements.

### Throughput and cursor response

| Terminal | ASCII MiB/s | ANSI color MiB/s | UTF-8 MiB/s | Cursor p95 in µs |
| --- | ---: | ---: | ---: | ---: |
| Rio 0.5.32 | 111.23 | 97.91 | 41.10 | 85.0 |
| Ghostty 1.4.0 | 98.46 | 77.70 | 72.00 | 89.0 |
| kitty 0.51.1 | 65.43 | 43.34 | 41.41 | 3,540.5 |
| JTerm 0.2 | 62.11 | 33.87 | 21.51 | 71.2 |
| Apple Terminal 2.15 | 37.30 | 20.27 | 19.13 | 148.4 |

Rates are medians of the per-session median rates. With an even number of sessions, averaging the two middle rates can yield a different result from converting the median time to a rate. Each session also measured 101 idle cursor queries. The last column shows the median of the session 95th percentiles.

### CPU and physical memory

| Terminal | Cursor query | App CPU time | Idle | Peak | After 2 s |
| --- | ---: | ---: | ---: | ---: | ---: |
| Rio 0.5.32 | 44.6 µs | 317.8 ms | 95.8 MiB | 107.2 MiB | 107.2 MiB |
| Ghostty 1.4.0 | 44.7 µs | 676.1 ms | 112.2 MiB | 161.5 MiB | 115.7 MiB |
| kitty 0.51.1 | 237.5 µs | 658.0 ms | 129.7 MiB | 140.3 MiB | 140.3 MiB |
| JTerm 0.2 | 50.8 µs | 586.4 ms | 47.4 MiB | 123.2 MiB | 75.0 MiB |
| Apple Terminal 2.15 | 137.6 µs | 1,006.1 ms | 58.8 MiB | 168.7 MiB | 101.7 MiB |

CPU time covers the terminal process, including 100 ms of settling time after each timed burst. It excludes the shell, benchmark writer, GPU and WindowServer. The memory columns show the process footprint after the idle interval, the lifetime high-water mark and the reading two seconds after the final burst. Every process reached a new peak during the benchmark. Fonts, history limits and graphics buffers affect these values. JTerm’s idle readings ranged from 44.9 to 63.7 MiB.

### Test conditions

- The first sessions used Apple Terminal, JTerm, Rio, kitty and Ghostty in that order. The next rounds ran kitty → JTerm → Ghostty → Rio, then Rio → Ghostty → JTerm → kitty, then Ghostty → Rio → kitty → JTerm.
- Apple Terminal and the first JTerm run used interactive login shells. JTerm repeats used a separate preferences domain and a temporary shell startup file. The app’s executable code matched the installed build. The other terminals launched the benchmark through a shell script.
- Rio used a [temporary configuration directory](https://rioterm.com/docs/config) with the existing font and color settings and a window size of 792 × 550. kitty and Ghostty used their defaults with explicit grid dimensions. The benchmark checked the actual pseudo-terminal size throughout each session.
- The initial Apple Terminal and JTerm runs used the [original benchmark](https://github.com/JudeMurphy/JTerm/blob/cabb8690bfc8b972211acaeaa8dffc54dc0a1511/Throughput.c). The later runs added host-process recognition for Rio, kitty and Ghostty. The payload, timing boundaries, query count and sampling intervals stayed the same. The current utility also prints the times previously calculated from the CSV files.

Rio’s total ranged from 257.5 to 312.2 ms, compared with 273.6 to 280.4 ms for Ghostty. The small difference between their medians is within the observed variation. The results describe this machine and workload.

## Original JTerm and Apple Terminal sessions

The table below preserves the first comparison, including the two post-run leak scans taken before the signing and Find changes. See [Reliability and memory](#reliability-and-memory) for the retest. The expanded comparison above includes three additional JTerm sessions.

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

The measured median rose by a factor of 2.42. A separate set of 101 unloaded cursor query round trips in 0.2 had a median of 28.7 µs and a 95th percentile of 55.1 µs. These earlier measurements used a different session and grid. The five-terminal comparison uses only the 104 × 29 sessions.

## Reliability and memory

| Exercise | Observed result |
| --- | --- |
| 43 upstream libvterm test files | No failures. The Perl runner emitted warnings during encoding and mouse tests. |
| 100 engine lifecycles, 100,000 fragmented input sequences and 7,700 resizes | AddressSanitizer and UndefinedBehaviorSanitizer passed. The standalone leaks scan found zero leaked bytes. |
| AppleScript command and returned tab, real PTY, working directory, profile round trip, split and tab restoration | Passed in the isolated app test. |
| Quit and relaunch with two tabs, custom name and a split | Both tabs, active selection, name and split were restored in the preview. |
| 30 window lifecycles after warm-up, including 10 splits | All 30 weak session references cleared. The differential scan found zero new leaks. |
| Inline Find | A case-insensitive match selected the expected text. The same search field reopened with the saved query. Return and Escape restored terminal focus. |

### Leak retest

| macOS `leaks` snapshot | Before | After Apple Development signing and inline Find |
| --- | ---: | ---: |
| Full test process, allocation stack logging enabled | 286 allocations, 18,720 bytes | 0 allocations, 0 bytes on three rebuilds |
| Installed app after the output benchmark, stack logging off | 288 allocations, 14,400 bytes | 0 allocations, 0 bytes |
| Installed app after the benchmark, Find and Clear Scrollback, stack logging off | 302 allocations, 14,624 bytes | 0 allocations, 0 bytes |

The full-process count varied slightly across ad hoc runs. An earlier scan reported 285 allocations and 18,576 bytes. All three root cycles traced to App Intents and LinkServices. A minimal AppKit app reproduced them. The macOS service log showed it rejected connections without a signing team and could also reject a freshly rebuilt bundle launched directly by executable path. The retest used an Apple Development identity and launched the bundle through LaunchServices. The service accepted the connection.

With signing fixed, closing the old Find dialog under accessibility observation still left eight allocations totaling 288 bytes with stack logging enabled. The stacks led to AppKit removing accessibility observers. Find now reuses an inline search field. The installed app passed the benchmark, Find and Clear Scrollback scans with stack logging both on and off, with accessibility observation active during the UI checks. The retest used a 101 × 28 window and 28 MiB of traffic including warm-ups.

Run `bash Tests/Leaks.sh` after [configuring signing](docs/guide.md#build-and-run). It checks the engine at exit, compares the test process against its warm baseline and scans the whole live process. No allocations are excluded. These snapshots cover the tested workflows and cannot guarantee leak freedom for every session.

## Compatibility limits

The reference is the [Apple Terminal guide](https://support.apple.com/guide/terminal/welcome/mac) and its [shortcut list](https://support.apple.com/guide/terminal/keyboard-shortcuts-trmlshtcts/mac). This release implements a subset. Profile fields, scripting commands, remote connection management, keyboard mapping, input method composition, complex emoji and accessibility differ. Search matches one display row at a time. The split has a fixed midpoint. Old scrollback retains its original column widths. Session restoration starts new shells and optional scrollback is plain text. No live remote connection, print job, long-duration soak or physical key-to-pixel measurement was attempted.
