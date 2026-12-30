"""Compare JCore replies from two trusted jterm-jobs builds using synthetic files.

Each JSON line measures one build in a paired trial. Wall times cover all clients
per wave after ready. CPU and peak RSS cover each runner's entire lifetime.
"""
import argparse
import json
import os
import random
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path


def frame(event):
    return json.dumps(event, separators=(",", ":"), sort_keys=True).encode() + b"\n"


def workload(root, size, width):
    files = {}
    for i in range(4):
        name = f"sample-{size}-{i}"
        line = f'{i} "JCore" \\'.ljust(63, chr(97 + i)) + "\n"
        files[name] = line * (size // 64)
        (root / name).write_bytes(files[name].encode())
    names = list(files)
    waves = []
    for wave in range(25):
        requests, queued, done = [], [], []
        for slot in range(width):
            number = wave * width + slot + 1
            name = names[(wave + slot) % len(names)]
            requests.append(frame(dict(op="read", id=number, reads=[["cat", name]])))
            queued.append(frame(dict(event="queued", id=number)))
            reply = dict(id=number, results=[dict(status=0, out=files[name])])
            done.append(frame(dict(event="done", id=number, ok=True, reply=reply)))
        waves.append((b"".join(requests), queued + done))
    return waves


def interrupted(signum, _):
    if signum == signal.SIGALRM:
        raise TimeoutError("jterm-jobs session exceeded 10 seconds")
    raise SystemExit(128 + signum)


def measure(command, root, count, waves):
    env = dict(LC_ALL="C", PATH="/usr/bin:/bin", HOME=str(root), TMPDIR=str(root))
    times, cpu, rss = [], [], []
    with ExitStack() as stack:
        # An anonymous file keeps a noisy runner from filling a second pipe.
        errors = stack.enter_context(tempfile.TemporaryFile(dir=root))
        clients = []
        start = time.perf_counter_ns()
        for _ in range(count):
            client = stack.enter_context(subprocess.Popen(
                command, cwd=root, env=env, stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, stderr=errors))
            stack.callback(client.kill)
            clients.append(client)
        signal.alarm(10)
        stack.callback(signal.alarm, 0)
        for client in clients:
            ready = json.loads(client.stdout.readline(4096))
            if (ready.get("event") != "ready" or ready.get("jobs") != 4
                    or ready.get("jcore") is not True or ready.get("logs") is not None):
                raise ValueError("expected a JCore-enabled four-job runner")
        startup = (time.perf_counter_ns() - start) / 1e6

        inputs = [c.stdin.fileno() for c in clients]
        readers = [c.stdout.readline for c in clients]
        for wave, (payload, expected) in enumerate(waves):
            start = time.perf_counter_ns()
            # One sub-PIPE_BUF write queues adjacent single reads together.
            for fd in inputs:
                if os.write(fd, payload) != len(payload):
                    raise IOError("short request write")
            received = [[read(65536) for _ in expected] for read in readers]
            times.append((time.perf_counter_ns() - start) / 1e6)
            for index, rows in enumerate(received):
                if rows == expected:
                    continue
                # Allow key reordering, but check every ID, ok, status and output byte.
                for row, want in zip(rows, expected):
                    if not row.endswith(b"\n") or frame(json.loads(row)) != want:
                        raise ValueError(f"wrong reply from client {index} in wave {wave}")
            del received  # Release these buffers outside the next timed wave.

        for client in clients:
            client.stdin.close()
        for client in clients:
            if client.stdout.read(1):
                raise ValueError("extra runner output")
            _, status, usage = os.wait4(client.pid, 0)
            client.returncode = os.waitstatus_to_exitcode(status)
            if client.returncode:
                raise subprocess.CalledProcessError(client.returncode, command)
            cpu.append((usage.ru_utime + usage.ru_stime) * 1000)
            rss.append(usage.ru_maxrss / (1048576 if sys.platform == "darwin" else 1024))
        if errors.tell():
            raise ValueError("unexpected runner stderr")
    return dict(startup_ms=startup, first_ms=times[0], warm_ms=statistics.median(times[1:]),
                warm_samples_ms=times[1:], client_cpu_ms=cpu, client_rss_mib=rss)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("before", "after", "core"):
        parser.add_argument(name, type=lambda s: str(Path(s).resolve(strict=True)))
    parser.add_argument("--rounds", type=int, default=11)
    parser.add_argument("--seed", type=int, default=301203)
    parser.add_argument("--clients", type=int, nargs="+", default=[1, 10, 30])
    args = parser.parse_args()
    if args.rounds < 1 or any(not 1 <= n <= 30 for n in args.clients):
        parser.error("use positive rounds and 1 to 30 clients")
    for sig in (signal.SIGALRM, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    rng = random.Random(args.seed)
    builds = dict(before=args.before, after=args.after)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for size in (64, 8192):
            for width in (1, 4):
                waves = workload(root, size, width)
                for count in args.clients:
                    for trial in range(args.rounds):
                        for method in rng.sample(list(builds), 2):
                            command = [builds[method], "--jobs", "4", "--jcore", args.core]
                            result = measure(command, root, count, waves)
                            print(json.dumps(dict(seed=args.seed, file_bytes=size, width=width,
                                                  clients=count, trial=trial, method=method,
                                                  **result)), flush=True)


if __name__ == "__main__":
    main()
