"""Standalone sleep-only check for the private benchmark runner."""
import sys
from pathlib import Path
from time import perf_counter

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Benchmarks"))
from owned_child import start

begin = perf_counter()
other, finish_other = start(["/bin/sleep", "10"])
child, finish = start(["/bin/sleep", "10"])
try:
    assert not finish()
    assert child.poll() is None
    for invalid in (None, -1, 0, 1, other.pid, other):
        try:
            finish(invalid)
        except TypeError:
            continue
        raise AssertionError("cleanup accepted an external target")
    assert finish(dry_run=False)
    assert child.returncode is not None and other.poll() is None
    assert finish(dry_run=False)
finally:
    finish(dry_run=False)
    finish_other(dry_run=False)
assert other.returncode is not None
print("sleep-only test seconds", perf_counter() - begin)
