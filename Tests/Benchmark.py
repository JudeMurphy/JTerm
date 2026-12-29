"""Check the sources sent to the real PTY benchmark build commands."""
from contextlib import contextmanager
import os
from pathlib import Path
import runpy
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch


@contextmanager
def chdir(folder):
    # The optional benchmark uses Python 3.11. Keep make test working on older Macs.
    previous = Path.cwd()
    os.chdir(folder)
    try:
        yield
    finally:
        os.chdir(previous)


def builds(*options):
    main = runpy.run_path("bench/run.py")["main"]
    sources = {Path.cwd(): "working"}
    built = {}

    def record(*args, **kw):
        if args[:2] == ("git", "rev-parse"):
            return SimpleNamespace(stdout=args[-1].split("^")[0])
        if args[:2] == ("git", "archive"):
            sources[Path(args[-1]).with_suffix("")] = args[2][:7]
        if args[0] == "rustc":
            Path(args[-1]).write_text(sources[kw["cwd"]])
        if args[0] == "clang":
            c = [p for p in args if isinstance(p, Path) and p.name in ("Terminal.c", "screen.c")]
            built[args[-1]] = sources[c[0].parent], sources[c[1].parents[2]], Path("engine.a").read_text()

    def skip(*a, **kw):
        pass

    main.__globals__.update(run=record, readers=skip, feeds=skip, print=skip,
                            contextlib=SimpleNamespace(chdir=chdir))
    with patch.object(sys, "argv", ["bench/run.py", *options]):
        main()
    return built


class Benchmark(unittest.TestCase):
    def test_missing_or_different_resized_grid_fails_before_timing(self):
        feeds = runpy.run_path("bench/run.py")["feeds"]
        grid = bytes(8*(3+30*60*6))
        for pair in [(b"", b""), (grid, grid[:-1]+b"x")]:
            def sample(command, file, chunk, mode, **kw):
                cells = pair[command == "./b-feed"] if mode == "1" else b""
                return SimpleNamespace(stdout=b"1 2 3\n"+cells)

            feeds.__globals__.update(run=sample, print=lambda *_: None)
            with self.assertRaises(ValueError):
                feeds(["a", "b"], "example")

    def test_reader_links_its_own_engine(self):
        pair = builds("--reader")
        self.assertEqual(pair["base-reader"], ("4468766",)*3)
        self.assertEqual(pair["trial-reader"], ("working",)*3)
        self.assertEqual(len(pair), 2)

    def test_erase_comparison_keeps_the_original_screen_pair(self):
        study = builds()
        self.assertEqual(study["A-reader"], ("efaa6cb", "28aa1af", "efaa6cb"))
        self.assertEqual(study["AB-reader"], ("efaa6cb",)*3)
        self.assertEqual(study["base-reader"], ("28aa1af",)*3)
        self.assertEqual(study["current-feed"], ("working",)*3)
        self.assertNotIn("current-reader", study)


if __name__ == "__main__":
    unittest.main()
