"""Compare two local JTerm builds on the same Mac. Pass the older build directory."""
import csv
import os
from pathlib import Path
import shutil
from statistics import median
import subprocess as sp
import sys
import tempfile


def engine(build, color, workflows):
    parser = sp.check_output([build / "parser"], text=True).splitlines()
    output = sp.check_output([build / "scrollback"], text=True)
    runs = list(csv.DictReader(output.splitlines()))
    assert len(runs) == 11 and runs[0]["run"] == "0"
    yield float(parser[-1].split()[-2])
    for metric in ("find_ms", "history_ms"):
        yield float(runs[0][metric])
        yield round(median(float(row[metric]) for row in runs[1:]), 5)
    if color:
        yield float(sp.check_output([build / "scrollback", "--color"], text=True))
    if workflows:
        yield float(sp.check_output([build / "scrollback", "--search"], text=True))
        times = sp.check_output([build / "scrollback", "--selection"], text=True).splitlines()
        assert len(times) == 11
        yield float(times[0])
        yield round(median(map(float, times[1:])), 5)


def excerpts(build):
    for mode in ("--rgb", "--styled", "--wide", "--ultrawide"):
        times = sp.check_output([build / "scrollback", mode], text=True).splitlines()
        assert len(times) == 12
        yield float(times[0])
        yield float(times[1])
        yield round(median(map(float, times[2:])), 5)


def resources(rows):
    # macOS may deny process accounting even when the timing probe succeeds.
    start = next(r["cpu_total_ms"] for r in rows if r["stage"] == "p95")
    end, peak = rows[-1]["cpu_total_ms"], rows[-1]["lifetime_peak_bytes"]
    if not (start and end and peak):
        print("Missing terminal process statistics, leaving unavailable fields blank", file=sys.stderr)
    return (round(float(end) - float(start), 4) if start and end else None,
            int(peak) if peak else None)


def terminal(build):
    # Use a private bundle ID and login files so no saved sessions are restored.
    with tempfile.TemporaryDirectory(dir=".build") as tmp:
        home = Path(tmp).resolve()
        app = home / "JTerm.app"
        shutil.copytree(build / "JTerm.app", app)
        sp.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                "local.judemurphy.JTermTiming", app / "Contents/Info.plist"], check=True)
        sp.run(["codesign", "-f", "-s", "-", app], check=True)
        (home / ".zshrc").write_text('unset HISTFILE\nsleep 1\nexec "$PROBE" "$ZDOTDIR"\n')
        env = dict(os.environ, ZDOTDIR=str(home), PROBE=str(Path(".build/throughput").resolve()))
        sp.run([app / "Contents/MacOS/JTerm", "-SaveText", "NO", "-Restore", "YES",
                "-LastLayout", '({frame = "{{400, 300}, {1025, 674}}"; tabs = ({});})'],
               env=env, timeout=30, check=True, stdout=sys.stderr)
        report, = home.glob("*.csv")
        rows = list(csv.DictReader(report.read_text().splitlines()))
        assert rows[-1]["stage"] == "end"
        assert all((r["cols"], r["rows"]) == ("104", "29") for r in rows)
        timed = [r for r in rows if int(r["bytes"]) and int(r["run"])]
        assert len(timed) == 21 and sum(int(r["bytes"]) for r in timed) == int(24.5 * 1024**2)
        yield round(sum(float(r["elapsed_ms"]) for r in timed), 4)
        yield next(r["elapsed_ms"] for r in rows if r["stage"] == "median")
        yield next(r["elapsed_ms"] for r in rows if r["stage"] == "p95")
        yield from resources(rows)


if __name__ == "__main__":
    old = Path(sys.argv[1])
    current = Path(".build")
    color = "--color" in sys.argv[2:]
    workflows = "--workflows" in sys.argv[2:]
    styles = "--styles" in sys.argv[2:]
    out = csv.writer(sys.stdout, lineterminator="\n")
    out.writerow(["pair", "build", "parser_ms", "first_find_ms", "repeat_find_ms",
                  "first_history_ms", "repeat_history_ms",
                  *(["first_color_ms"] if color else []),
                  *(["first_log_find_ms", "first_selection_ms", "repeat_selection_ms"] if workflows else []),
                  *([f"{mode}_{metric}_ms" for mode in ("rgb", "styled", "wide", "ultrawide")
                     for metric in ("feed", "first", "repeat")] if styles else []),
                  "pty_ms", "cursor_ms", "p95_ms",
                  "burst_cpu_ms", "peak_bytes"])
    for i in range(4):
        for path in ([current, old] if i % 2 else [old, current]):
            out.writerow([i + 1, "previous" if path == old else "universal",
                          *engine(path, color, workflows), *(excerpts(path) if styles else []), *terminal(path)])
            sys.stdout.flush()
