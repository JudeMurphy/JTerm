"""Compare two headless Grid.m builds. Emit one JSON record per timed group."""
import argparse
from collections import defaultdict
import json
import math
from pathlib import Path
import random
from statistics import median
import subprocess
import time


KINDS = ("empty", "log", "dense", "color", "unicode", "history", "selection",
         "edit", "scroll", "repaint", "history-step", "history-half", "history-page")
CASES = {f"{size}/{kind}" for size in ("80x24", "164x48", "240x92") for kind in KINDS}


def run(binary, clients, repeats):
    command = [str(binary.resolve()), str(repeats)]
    if clients > 1:
        # Keep each worker's entire report, even when 30 reports share the output budget.
        command = ["jterm-jobs", "run", "--jobs", str(clients), "--limit", "0"] + command + ([":::"] + command) * (clients-1)
    start = time.perf_counter_ns()
    output = subprocess.check_output(command, text=True, timeout=60)
    elapsed = (time.perf_counter_ns()-start)/1e6
    samples = defaultdict(list)
    peaks = []
    for line in output.splitlines():
        if line.startswith("grid,"):
            _, rows, cols, kind, count, wall, cpu = line.split(",")
            key = f"{cols}x{rows}/{kind}"
            if key not in CASES or int(count) != max(1, repeats*4096//(int(rows)*int(cols))):
                raise ValueError("unexpected grid workload")
            times = float(wall), float(cpu)
            if not all(math.isfinite(t) and t >= 0 for t in times):
                raise ValueError("invalid grid time")
            samples[key].append(times)
        elif line.startswith("peak,"):
            peaks.append(int(line.split(",")[1])/2**20)
        elif not line.startswith("== "):
            raise ValueError("unexpected worker output")
    if len(peaks) != clients or min(peaks) <= 0 or samples.keys() != CASES or any(len(v) != clients for v in samples.values()):
        raise ValueError("incomplete grid run")
    return dict(group_ms=elapsed, peak_mib=median(peaks),
                grid_us={key: list(map(median, zip(*v))) for key, v in samples.items()})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--clients", type=int, choices=[1, 10, 30], default=1)
    parser.add_argument("--rounds", type=int, default=31)
    parser.add_argument("--repeats", type=int, default=300)
    parser.add_argument("--seed", type=int, default=2846)
    args = parser.parse_args()
    if args.rounds < 1 or not 1 <= args.repeats <= 10000:
        parser.error("use a positive round count and 1 to 10000 repeats")
    rng = random.Random(args.seed)
    for trial in range(args.rounds):
        for name in rng.sample(["before", "after"], 2):
            data = run(getattr(args, name), args.clients, args.repeats)
            print(json.dumps(dict(trial=trial, version=name, clients=args.clients, **data)), flush=True)


if __name__ == "__main__":
    main()
