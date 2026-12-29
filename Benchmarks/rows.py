"""Compare two Parser.c builds with an optional libghostty-vt build, checking every grid."""
import argparse
import json
import math
from pathlib import Path
import random
import subprocess
import tempfile


CASES = ("plain", "color", "utf8", "wrap", "region", "edit", "repaint", "single", "tiny", "steady", "tiny_edit")
SIZES = (8388608, 4194304, 4194304, 4194304, 4194304, 425984, 3148800, 524288, 24576, 524288, 40960)


def run(binary, path):
    output = subprocess.check_output([binary.resolve(), "--rows", path], text=True, timeout=20)
    rows = output.splitlines()
    if len(rows) != len(CASES)+1:
        raise ValueError("incomplete parser report")
    timings = {}
    for k, name in enumerate(CASES):
        index, size, repeats, wall, cpu = rows[k].split()
        if int(index) != k or int(size)*int(repeats) != SIZES[k]:
            raise ValueError(f"unexpected workload for {name}")
        sample = [float(wall), float(cpu)]
        if not all(math.isfinite(t) and t > 0 for t in sample):
            raise ValueError(f"invalid timing for {name}")
        timings[name] = sample
    label, peak = rows[-1].split()
    if label != "peak" or int(peak) <= 0:
        raise ValueError("missing peak memory")
    grids = path.read_bytes()
    path.unlink()
    if len(grids) != len(CASES)*2*(104*29*4+4):
        raise ValueError("incomplete grids")
    return grids, dict(ms=timings, peak_bytes=int(peak))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--ghostty", type=Path)
    parser.add_argument("--rounds", type=int, default=61)
    parser.add_argument("--seed", type=int, default=291924)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("use a positive round count")
    rng = random.Random(args.seed)
    builds = {"before": args.before, "after": args.after}
    if args.ghostty:
        builds["ghostty"] = args.ghostty
    reference = None
    with tempfile.TemporaryDirectory() as tmp:
        for trial in range(-1, args.rounds):
            record = {}
            for name in rng.sample(list(builds), len(builds)):
                grids, record[name] = run(builds[name], Path(tmp)/"grids")
                if reference is None:
                    reference = grids
                elif grids != reference:
                    raise ValueError(f"{name} changed text or cursor in trial {trial}")
            if trial >= 0:
                print(json.dumps(dict(trial=trial, **record)), flush=True)


if __name__ == "__main__":
    main()
