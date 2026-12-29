"""Compare simultaneous first reads in fresh jterm-jobs sessions with installed JCore."""
import argparse
import json
import random
import statistics
import subprocess
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path


def first_read(tool, count, root):
    request = b'{"op":"read","id":1,"reads":[["head","-n","1","sample"]]}\n'
    expected = {"id": 1, "results": [{"status": 0, "out": "first\n"}]}
    with ExitStack() as stack:
        clients = [stack.enter_context(subprocess.Popen(
            [tool, "--jobs", "4"], cwd=root, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)) for _ in range(count)]
        for client in clients:
            hello = json.loads(client.stdout.readline())
            if hello.get("event") != "ready" or not hello.get("jcore"):
                raise RuntimeError("requires installed JCore and an eligible account")
        start = time.monotonic_ns()
        for client in clients:
            client.stdin.write(request)
            client.stdin.flush()
        replies = [(p.stdout.readline(), p.stdout.readline()) for p in clients]
        ms = (time.monotonic_ns() - start) / 1e6
        for client in clients:
            client.stdin.close()
        for client in clients:
            if client.wait(timeout=5) or client.stderr.read() or client.stdout.read():
                raise RuntimeError("unclean session shutdown")
    disabled = 0
    for queued, done in replies:
        reply = json.loads(done)
        if (json.loads(queued) != {"event": "queued", "id": 1}
                or reply.get("id") != 1 or reply.get("event") != "done"):
            raise RuntimeError("unexpected job events")
        if reply.get("ok") is False and reply.get("error") == "JCore disabled":
            disabled += 1
        elif reply.get("ok") is not True or reply.get("reply") != expected:
            raise RuntimeError("incorrect first read")
    return disabled, ms


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    parser.add_argument("--rounds", type=int, default=100)
    parser.add_argument("--seed", type=int, default=291836)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("rounds must be positive")
    rng = random.Random(args.seed)
    tools = {"before": args.before.resolve(), "after": args.after.resolve()}
    failed = False
    with tempfile.TemporaryDirectory() as root:
        Path(root, "sample").write_text("first\nsecond\n")
        for count in (1, 10, 30):
            misses = dict.fromkeys(tools, 0)
            timings = {key: [] for key in tools}
            for _ in range(args.rounds):
                pair = {}
                for key in rng.sample(list(tools), 2):
                    lost, ms = first_read(tools[key], count, root)
                    misses[key] += lost
                    if not lost:
                        pair[key] = ms
                if len(pair) == 2:
                    for key in tools:
                        timings[key].append(pair[key])
            failed |= bool(misses["after"])
            print(count, "sessions per version", count * args.rounds, "disabled", misses,
                  "complete pairs", len(timings["before"]), "median ms",
                  {k: round(statistics.median(v), 3) if v else None for k, v in timings.items()},
                  flush=True)
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
