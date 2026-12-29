"""Headless replay on macOS. Optional Blood archives never leave the temporary build."""
import argparse
import contextlib
import hashlib
import os
import platform
import random
import re
import select
import shutil
import statistics as st
import subprocess as sp
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
BASE = "28aa1affdf220fcdba50c30bca38237f96ff5073"
STUDY = "efaa6cb1550d22cf02c31c7dca3630c16330962f"
PINS = ["d480f13c805a11a829297fd5dcc9cb0cef71fbcbbacae87725dd3edaabdbe566",
        "26bbe6ab2fc277aca02817b9020e592d89e1af0b32552dfbc6a0aa7e460205ca"]
rng = random.Random(29047)
names = ["less", "vim", "top", "git", "help", "json", "unicode"]


def run(*args, **kw):
    return sp.run(args, check=True, **kw)


def compile_core(label, source, screen, extra=(), *, feed=True, reader=True):
    flags = ["clang", "-O3", "-flto", "-fstack-protector-strong", "-I.",
             "-I"+str(source), "-I"+str(source/"vendor/include"), "-I"+str(source/"vendor/src")]
    core = [source/"Terminal.c", screen, *(p for p in sorted((source/"vendor/src").glob("*.c"))
                                        if p.name != "screen.c"), "engine.a"]
    if feed:
        run(*flags, HERE/"Feed.c", *core, *extra, "-o", label+"-feed")
    if reader:
        run(*flags, "-fobjc-arc", "-framework", "Cocoa", HERE/"Reader.m", *core, "-o", label+"-reader")


def blood(tmp, archives, source):
    if platform.machine() != "arm64" or int(platform.mac_ver()[0].split(".")[0]) < 15:
        raise SystemExit("Blood requires Apple silicon and macOS 15 or later")
    for name, archive, pin in zip(["kit", "src"], archives, PINS):
        shutil.copyfile(archive, "input.tar.gz")
        if hashlib.sha256(Path("input.tar.gz").read_bytes()).hexdigest() != pin:
            raise SystemExit("Archive SHA-256 mismatch")
        Path(name).mkdir()
        run("tar", "-xf", "input.tar.gz", "-C", name, "--strip-components="+str(int(name == "src")))
    dest = Path("src/apps/vt49")
    dest.mkdir()
    shutil.copy(HERE/"package.blood", dest)
    (dest/"main.blood").write_text((HERE/"main.blood").read_text()+"\n"+(HERE/"erase.blood").read_text())
    sandbox = ["/usr/bin/sandbox-exec", "-D", f"TMP={tmp}", "-p",
               '(version 1)(allow default)(deny network*)(deny file-write*)'
               '(allow file-write* (subpath (param "TMP")) (literal "/dev/null"))']
    env = dict(HOME=str(tmp), TMPDIR=str(tmp), PATH="/usr/bin:/bin", BLOOD_NO_UPDATE="1",
               BLOOD_HOME=str(tmp/"kit"), BLOOD_CACHE_DIR=str(tmp/"cache"))
    run(*sandbox, tmp/"kit/blood", "build", "apps/vt49", "--release", "--emit", "staticlib",
        "--emit-header", tmp/"v.h", "-o", tmp/"libvt.a", cwd="src", env=env)
    marker = "    for(int col = rect.start_col; col < end; col++, cell++) {\n\n      if(selective"
    text = (source/"vendor/src/screen.c").read_text()
    if text.count(marker) != 1:
        raise ValueError("Row erase implementation changed")
    call = """    _Static_assert(sizeof(ScreenCell)==36 && offsetof(ScreenCell,pen)==24 && sizeof(ScreenPen)==12,"layout");
    if (!selective && end > rect.start_col) {
      size_t size = (end-rect.start_col)*sizeof(ScreenCell);
      size_t done = vt49_erase((uint8_t*)cell,size,(const uint8_t*)&blank,sizeof blank);
      if (blood_last_trap_code() || done != size) abort();
      continue;
    }
"""
    Path("trial.c").write_text('#include "v.h"\n'+text.replace(marker, call+marker))
    compile_core("trial", source, "trial.c", ["-DWITH_BLOOD", "libvt.a"], reader=False)
    return sandbox


def readers(arms, jobs, cases, pairs, detail=False, mode="bulk"):
    labels = ["1KiB", "1025B", "8KiB", "64KiB", "128KiB", "json"] if mode in ("size", "mixed") else names

    def line(p):
        if not select.select([p.stdout], [], [], 40)[0]:
            raise TimeoutError("reader")
        return p.stdout.readline()

    with contextlib.ExitStack() as stack:
        ps = [stack.enter_context(sp.Popen(["./"+a+"-reader", str(jobs), mode],
              stdin=sp.PIPE, stdout=sp.PIPE, bufsize=0)) for a in arms]
        for p in ps:
            if line(p) != b"ready\n":
                raise RuntimeError("reader startup")
        orders = {k: rng.sample([0, 1]*(pairs//2), pairs) for k in cases}
        rows = {k: [[], []] for k in cases}
        for i in range(pairs):
            for k in rng.sample(cases, len(cases)):
                first = orders[k][i]
                for j in (first, 1-first):
                    ps[j].stdin.write(str(k).encode())
                    result = list(map(int, line(ps[j]).split()))
                    if len(result) != 3+4*jobs:
                        raise RuntimeError("incomplete reader result")
                    rows[k][j].append(result)
                a, b = rows[k]
                if a[-1][3+jobs:] != b[-1][3+jobs:]:
                    raise ValueError("cursor or history mismatch")
        for p in ps:
            p.stdin.close()
        for p in ps:
            if p.wait(timeout=20):
                raise RuntimeError("reader failed")
        for k, pair in rows.items():
            def metrics(side):
                wall = sorted(r[0] for r in side)
                return (round(st.median(wall)/1e6, 5), round(wall[(95*pairs-1)//100]/1e6, 5))
            print(mode, labels[k], jobs, *map(metrics, pair))
            if detail:
                for label, side in zip(arms, pair):
                    cpu = st.median(r[1] for r in side) / 1e6
                    keys = sorted(t for r in side for t in r[3:3+jobs])
                    p95 = keys[(95*len(keys)-1)//100] / 1e3
                    first = f", first {st.median(r[3] for r in side)/1e3:.2f} us" if mode == "mixed" else ""
                    print(f"  {label} CPU {cpu:.4f} ms, peak {max(r[2] for r in side)/2**20:.2f} MiB, "
                          f"key echo {st.median(keys)/1e3:.2f} us, p95 {p95:.2f} us{first}")
                print("  trial wins (wall, CPU)", *(sum(b[i] < a[i] for a, b in zip(*pair)) for i in (0, 1)))


def feeds(arms, name, modes=(0, 0), sandbox=(), chunk=4096):
    def sample(j, mode):
        prefix = sandbox if arms[j] == "trial" else []
        data = run(*prefix, "./"+arms[j]+"-feed", "rec/"+name, str(chunk),
                   str(mode), stdout=sp.PIPE).stdout
        line, cells = data.split(b"\n", 1)
        if mode:
            history = int.from_bytes(cells[:8], sys.byteorder)
            if history > 4970 or len(cells) != 8*(3+(history+30)*60*6):
                raise ValueError(f"{arms[j]} returned an incomplete resized grid for {name}")
        return line, cells

    # Mode zero measures RSS without allocating the result grid. Verify it separately.
    if not any(modes) and sample(0, 1)[1] != sample(1, 1)[1]:
        raise ValueError(f"{name} changed resized state between {arms[0]} and {arms[1]}")
    rates = [[], []]
    for first in rng.sample([0, 1]*15, 30):
        for j in (first, 1-first):
            line, cells = sample(j, modes[j])
            rates[j].append(list(map(float, line.split())))
            if j == first:
                reference = cells
            elif cells != reference:
                print(name, chunk, "different state, excluded")
                return
    print(name, chunk, *[tuple(round(st.median(x), 3) for x in zip(*side)) for side in rates])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--blood", nargs=2, metavar=("KIT", "SOURCE"), type=Path)
    parser.add_argument("--reader", nargs="?", metavar="COMMIT", const="44687668368272e44e4faa5e2e0201e473c7b5ab",
                        help="compare PTY readers with a trusted local commit (default 4468766)")
    args = parser.parse_args()
    if args.reader is not None and not re.fullmatch("[0-9a-fA-F]{7,40}", args.reader):
        parser.error("--reader takes a commit ID")
    if args.reader and args.blood:
        parser.error("--reader and --blood measure different layers")
    archives = [x.resolve() for x in args.blood or []]
    with tempfile.TemporaryDirectory() as folder, contextlib.chdir(folder):
        tmp = Path.cwd()
        run(sys.executable, "-I", HERE/"capture.py")
        revision = run("git", "rev-parse", "--verify", (args.reader or BASE)+"^{commit}",
                       cwd=ROOT, text=True, stdout=sp.PIPE).stdout.strip()

        def extract(label, commit):
            source = tmp/label
            source.mkdir()
            archive = tmp/(label+".tar")
            run("git", "archive", commit, "-o", archive, cwd=ROOT)
            run("tar", "-xf", archive, "-C", source)
            return source

        def engine(source):
            run("rustc", "--edition", "2024", "-O", "-C", "panic=abort", "-C", "lto=fat",
                "-C", "codegen-units=1", "--crate-type", "staticlib", "Engine.rs", "-o", tmp/"engine.a", cwd=source)

        base = extract("base", revision)
        engine(base)
        compile_core("base", base, base/"vendor/src/screen.c", feed=not args.reader)
        if args.reader:
            engine(ROOT)
            compile_core("trial", ROOT, ROOT/"vendor/src/screen.c", feed=False)
            print(f"PTY wall (median, p95) ms: {revision} / trial, 100 pairs, median CPU and key echo")
            for mode, counts, cases in (
                ("bulk", (1, 10, 30), range(6)),
                ("idle", (1, 2), (3, 4, 5)),
                ("size", (1, 3), range(6)),
                ("mixed", (3, 10, 30, 40), (0, 1, 2, 5)),
            ):
                for n in counts:
                    readers(["base", "trial"], n, cases, 100, detail=True, mode=mode)
            return

        # Only the two original revisions have interchangeable screen implementations.
        study = extract("study", STUDY)
        engine(study)
        compile_core("A", study, base/"vendor/src/screen.c")
        compile_core("AB", study, study/"vendor/src/screen.c")
        print(f"Historical comparison: {BASE} / {STUDY}")
        print("Session (median, p95) ms: A / AB")
        for n in (1, 8, 30):
            readers(["A", "AB"], n, range(4), 300)
        print("Session (median, p95) ms: base / A")
        for n in (1, 30):
            readers(["base", "A"], n, [5], 30)
        print("Engine only (MB/s, resize ms, peak MiB): base / A then A / AB")
        feeds(["base", "A"], "unicode")
        for name in names[:5]:
            feeds(["A", "AB"], name)
        if archives:
            sandbox = blood(tmp, archives, study)
            print("Row erase: AB / Blood")
            for name in names[:5]:
                feeds(["AB", "trial"], name, (1, 1), sandbox)
            print("Whole engines: base / Blood, compare resized state")
            streams = [b"hello tools, a plain line of text numbered 0123456789.\r\n",
                       b"\033[1;32mPASS\033[0m compiler unit tests 42 of 42 complete\r\n",
                       "UTF-8 café 世界 é sample output\r\n".encode(),
                       b"\033[H\033[2Krender\033[4;12H\033[31mwarning\033[0m\033[6;1H\033[Kok",
                       b"abcdefghijklmnop", b"a\xff" b"b\xc0\xaf" b"c\xe2(\xa1\r\n"]
            for name, stream in zip(["ascii", "color", "wide", "tui", "long", "invalid"], streams):
                Path("rec", name).write_bytes(stream)
                for chunk in (1, 4096, 65536):
                    feeds(["base", "trial"], name, (1, 2), sandbox, chunk)

        engine(ROOT)
        compile_core("current", ROOT, ROOT/"vendor/src/screen.c", reader=False)
        print("Engine only (MB/s, resize ms, peak MiB): AB / current")
        for name in names:
            feeds(["AB", "current"], name)


if __name__ == "__main__":
    main()
