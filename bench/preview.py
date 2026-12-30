"""Time four source previews in each headless session. Run on a trusted JTerm checkout."""
import argparse
import json
import os
import random
import re
import shutil
import signal
import statistics
import subprocess
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path


def check(client, number, expected, read):
    size = 0
    output = bytearray()
    while True:
        frame = client.stdout.readline()
        size += len(frame)
        event = json.loads(frame)
        if event["id"] != number:
            raise ValueError("unexpected job ID")
        if event["event"] == "done":
            break
        if event["event"] == "output":
            if read or event["stream"] != "stdout" or event["offset"] != len(output):
                raise ValueError("unexpected output")
            output.extend(event["text"].encode())
        elif event["event"] not in ("queued", "started"):
            raise ValueError("unexpected event")
    if not event["ok"]:
        raise ValueError("job failed")
    if read:
        if event["reply"] != {"id": number, "results": expected}:
            raise ValueError("incorrect JCore results")
    elif (event["status"] or event["truncated"] or event["stderr_bytes"]
          or event["stdout_bytes"] != len(expected) or output != expected):
        raise ValueError("incorrect program output")
    return size


def expired(*_):
    raise TimeoutError("runner did not finish")


def wave(command, env, root, count, request, expected):
    payloads = [json.dumps(dict(request, id=i)).encode() + b"\n" for i in range(1, 6)]
    times, sizes, usage = [], [], []
    with ExitStack() as stack:
        signal.alarm(30)
        stack.callback(signal.alarm, 0)
        start = time.perf_counter_ns()
        clients = []
        for _ in range(count):
            client = stack.enter_context(subprocess.Popen(
                command, cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE))
            stack.callback(client.kill)
            clients.append(client)
        for client in clients:
            ready = json.loads(client.stdout.readline())
            if ready.get("event") != "ready" or ready.get("jobs") != 1 or not ready.get("jcore"):
                raise ValueError("expected a JCore-enabled runner")
        for i, payload in enumerate(payloads, 1):
            sent = time.perf_counter_ns()
            for client in clients:
                client.stdin.write(payload)
                client.stdin.flush()
            for client in clients:
                sizes.append(check(client, i, expected, request["op"] == "read"))
            times.append((time.perf_counter_ns() - (start if i == 1 else sent)) / 1e6)
        for client in clients:
            client.stdin.close()
        for client in clients:
            _, status, ru = os.wait4(client.pid, 0)
            client.returncode = os.waitstatus_to_exitcode(status)
            if client.returncode or client.stdout.read() or client.stderr.read():
                raise ValueError("unclean shutdown")
            usage.append(ru)
        total = (time.perf_counter_ns() - start) / 1e6
    return dict(first_ms=times[0], warm_ms=statistics.median(times[1:]), session_ms=total,
                cpu_ms=1000 * statistics.mean(u.ru_utime + u.ru_stime for u in usage),
                rss_mib=statistics.median(u.ru_maxrss for u in usage) / (1 << 20),
                reply_bytes=statistics.median(sizes))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("jobs", "before", "after", "core"):
        parser.add_argument(name, type=lambda s: str(Path(s).resolve(strict=True)))
    parser.add_argument("--rounds", type=int, default=17)
    parser.add_argument("--clients", nargs="+", type=int, default=[1, 10, 30])
    parser.add_argument("--seed", type=int, default=301042)
    args = parser.parse_args()
    signal.signal(signal.SIGALRM, expired)
    if args.rounds < 1 or any(not 1 <= n <= 30 for n in args.clients):
        parser.error("use positive rounds and 1 to 30 clients")
    rng = random.Random(args.seed)
    root = Path(__file__).resolve().parents[1]
    names = ["Session.m", "Engine.rs", "Terminal.c", "Renderer.m"]
    pattern = "if |return"
    expected, reads, batch = [], [], ["batch"]
    for name in names:
        rows = (root / name).read_bytes().split(b"\n")
        matches = [line[:80] for line in rows if re.search(pattern.encode(), line)][:5]
        if len(set(matches)) != 5:
            raise ValueError(f"{name} needs five distinct matches")
        expected.append(dict(status=0, out="".join(m.decode("ascii") + "\n" for m in matches)))
        reads.append(["preview", "rg", "80", "-N", "-m", "5", pattern, name])
        if len(batch) > 1:
            batch.append(":::")
        batch += ["rg", pattern, name, "::", "cut", "-c1-80", "::", "head", "-5"]
    plain = "".join(r["out"] for r in expected).encode()
    methods = dict(before=dict(op="run", argv=[args.before, *batch]),
                   after=dict(op="run", argv=[args.after, *batch]),
                   jcore=dict(op="read", reads=reads))
    for name in ("awk", "mawk"):
        if program := shutil.which(name):
            script = "FNR==1{n=0} /if |return/{print substr($0,1,80);if(++n==5)nextfile}"
            methods[name] = dict(op="run", argv=[str(Path(program).absolute()), script, *names])
    command = [args.jobs, "--jobs", "1", "--jcore", args.core]
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(LC_ALL="C", PATH="/usr/bin:/bin", HOME=tmp, TMPDIR=tmp)
        for count in args.clients:
            for trial in range(args.rounds):
                for method in rng.sample(list(methods), len(methods)):
                    result = wave(command, env, root, count, methods[method],
                                  expected if method == "jcore" else plain)
                    print(json.dumps(dict(clients=count, trial=trial, method=method, **result)))


if __name__ == "__main__":
    main()
