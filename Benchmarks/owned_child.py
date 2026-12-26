"""Cleanup capability for a single child of this runner. No process discovery."""
import os
import subprocess


def start(argv, **options):
    owner = os.getpid()
    child = subprocess.Popen(argv, **options)
    original = child.pid

    def finish(*, dry_run=True):
        if os.getpid() != owner or original <= 1 or child.pid != original:
            print("Unverified child, left untouched", flush=True)
            return False
        if child.poll() is not None:
            return True
        if dry_run is not False:
            print("Dry run: direct child still running", original, flush=True)
            return False
        child.terminate()
        try:
            child.wait(timeout=2)
        except subprocess.TimeoutExpired:
            print("Direct child still running", original, flush=True)
            return False
        return True

    return child, finish
