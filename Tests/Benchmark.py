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


def builds(*options, profiles=None):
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

    def readers(arms, jobs, cases, pairs, detail=False, mode="bulk"):
        if profiles is not None:
            profiles[mode, jobs] = (tuple(cases), pairs)

    main.__globals__.update(run=record, readers=readers, feeds=skip, print=skip,
                            contextlib=SimpleNamespace(chdir=chdir))
    with patch.object(sys, "argv", ["bench/run.py", *options]):
        main()
    return built


class Benchmark(unittest.TestCase):
    def test_parser_rejects_coalesced_writes_with_identical_total_bytes(self):
        run = runpy.run_path("Benchmarks/rows.py")["run"]
        run.__globals__["CASES"] = {"plain": (16384, 512)}
        grids = SimpleNamespace(read_bytes=lambda: bytes(2*(104*29*4+4)), unlink=lambda: None)
        # One 8 MiB call would skip the overhead of 512 separate 16 KiB writes.
        with patch("subprocess.check_output", return_value="0 8388608 1 1 1\npeak 1\n"):
            with self.assertRaisesRegex(ValueError, "unexpected workload for plain"):
                run(Path("parser"), grids)

    def test_grid_rejects_substituted_dimensions_with_right_record_count(self):
        run = runpy.run_path("Benchmarks/grid.py")["run"]
        for count in (30, 39):
            records = "".join(f"grid,1,1,case{i},4096,1,1\n" for i in range(count))
            with patch("subprocess.check_output", return_value=records+"peak,1\n"):
                with self.assertRaises(ValueError):
                    run(Path("grid"), 1, 1)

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
        profiles = {}
        pair = builds("--reader", profiles=profiles)
        for jobs in (1, 10, 30):
            self.assertEqual(profiles["bulk", jobs], (tuple(range(6)), 100))
        self.assertEqual(profiles["idle", 1], ((3, 4, 5), 100))
        self.assertEqual(profiles["size", 1], (tuple(range(6)), 100))
        for jobs in (3, 10, 30, 40):
            self.assertEqual(profiles["mixed", jobs], ((0, 1, 2, 5), 100))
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
