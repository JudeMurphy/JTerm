"""macOS, warm file, fresh clients. Usage: jobs-output.py BEFORE AFTER SEED ROUNDS"""
import os
import random
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from statistics import median


def wave(argv, clients):
    children = []
    usage = []
    start = time.perf_counter_ns()
    try:
        for _ in range(clients):
            children.append(os.posix_spawn(argv[0], argv, os.environ, file_actions=[
                (os.POSIX_SPAWN_OPEN, 1, os.devnull, os.O_WRONLY, 0)]))
    finally:
        for pid in children:
            _, status, ru = os.wait4(pid, 0)
            usage.append((status, ru))
    ms = (time.perf_counter_ns() - start) / 1e6
    assert all(status == 0 for status, _ in usage), usage
    return (ms, 1000 * sum(r.ru_utime + r.ru_stime for _, r in usage) / clients,
            median(r.ru_maxrss for _, r in usage) / 2**20)


before, after, seed, rounds = sys.argv[1:]
rng = random.Random(int(seed))
print("seed", seed, "rounds", rounds)
print("bytes clients route median_wall_ms cpu_ms_per_client peak_MiB_per_client wins_vs_before")
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / "input"
    for size in (4096, 2**20, 16 * 2**20):
        data = bytes(range(256)) * (size // 256)
        path.write_bytes(data)
        cat = ["/bin/cat", str(path)]
        commands = {"direct": cat, "bash": ["/bin/bash", "--noprofile", "--norc",
                    "-c", '/bin/cat "$1"; exit $?', "bench", str(path)]}
        for name, exe in [("before", before), ("after", after)]:
            commands[name] = [exe, "run", "--jobs", "1", "--limit", "0", *cat]
        for name, argv in commands.items():
            result = subprocess.run(argv, check=True, capture_output=True)
            assert not result.stderr
            if name in ("before", "after"):
                header, body = result.stdout.split(b"\n", 1)
                assert header.startswith(b"== 1/1 exit 0, ") and body.startswith(data)
                assert body[size:].startswith(b"\n== 1 jobs, ") and body.endswith(b"all ok\n")
            else:
                assert result.stdout == data
        for clients in (1, 10, 30):
            samples = {name: [] for name in commands}
            for _ in range(int(rounds)):
                for name in rng.sample(list(commands), len(commands)):
                    samples[name].append(wave(commands[name], clients))
            for name, rows in samples.items():
                wins = sum(a[0] < b[0] for a, b in zip(rows, samples["before"]))
                print(size, clients, name, *(round(median(v), 4) for v in zip(*rows)), wins)
