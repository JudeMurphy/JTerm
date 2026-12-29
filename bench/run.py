"""Headless replay on macOS. Optional Blood archives never leave the temporary build."""
import argparse
import contextlib
import hashlib
import os
import platform
import random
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
PINS = ["d480f13c805a11a829297fd5dcc9cb0cef71fbcbbacae87725dd3edaabdbe566",
        "26bbe6ab2fc277aca02817b9020e592d89e1af0b32552dfbc6a0aa7e460205ca"]
rng = random.Random(29047)
names = ["less", "vim", "top", "git", "help", "json", "unicode"]


def run(*args, **kw):
    return sp.run(args, check=True, **kw)


def compile_core(label, source, screen, extra=()):
    flags = ["clang", "-O3", "-flto", "-fstack-protector-strong", "-I.",
             "-I"+str(source), "-I"+str(source/"vendor/include"), "-I"+str(source/"vendor/src")]
    core = [source/"Terminal.c", screen, *(p for p in sorted((source/"vendor/src").glob("*.c"))
                                        if p.name != "screen.c"), "engine.a"]
    run(*flags, HERE/"Feed.c", *core, *extra, "-o", label+"-feed")
    if not extra:
        run(*flags, "-fobjc-arc", "-framework", "Cocoa", HERE/"Reader.m", *core, "-o", label+"-reader")


def blood(tmp, archives):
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
    text = (ROOT/"vendor/src/screen.c").read_text()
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
    compile_core("trial", ROOT, "trial.c", ["-DWITH_BLOOD", "libvt.a"])
    return sandbox


def readers(arms, jobs, cases, pairs, detail=False):
    def line(p):
        if not select.select([p.stdout], [], [], 40)[0]:
            raise TimeoutError("reader")
        return p.stdout.readline()

    with contextlib.ExitStack() as stack:
        ps = [stack.enter_context(sp.Popen(["./"+a+"-reader", str(jobs)],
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
            print(names[k], jobs, *map(metrics, pair))
            if detail:
                for label, side in zip(arms, pair):
                    cpu = st.median(r[1] for r in side) / 1e6
                    keys = st.median(t for r in side for t in r[3:3+jobs]) / 1e3
                    print(f"  {label} CPU {cpu:.4f} ms, key echo {keys:.2f} us")
                print("  trial wins (wall, CPU)", *(sum(b[i] < a[i] for a, b in zip(*pair)) for i in (0, 1)))


def feeds(arms, name, modes=(0, 0), sandbox=(), chunk=4096):
    rates = [[], []]
    for first in rng.sample([0, 1]*15, 30):
        for j in (first, 1-first):
            prefix = sandbox if arms[j] == "trial" else []
            data = run(*prefix, "./"+arms[j]+"-feed", "rec/"+name, str(chunk),
                       str(modes[j]), stdout=sp.PIPE).stdout
            line, cells = data.split(b"\n", 1)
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
    parser.add_argument("--reader", action="store_true", help="compare PTY reader contention only")
    args = parser.parse_args()
    if args.reader and args.blood:
        parser.error("--reader and --blood measure different layers")
    archives = [x.resolve() for x in args.blood or []]
    with tempfile.TemporaryDirectory() as folder, contextlib.chdir(folder):
        tmp = Path.cwd()
        run(sys.executable, "-I", HERE/"capture.py")
        revision = "44687668368272e44e4faa5e2e0201e473c7b5ab" if args.reader else BASE
        run("git", "archive", revision, "-o", tmp/"base.tar", cwd=ROOT)
        base = tmp/"base"
        base.mkdir()
        run("tar", "-xf", "base.tar", "-C", base)
        run("rustc", "--edition", "2024", "-O", "-C", "panic=abort", "-C", "lto=fat",
            "-C", "codegen-units=1", "--crate-type", "staticlib", "Engine.rs", "-o", tmp/"engine.a", cwd=ROOT)
        if args.reader:
            for label, source in [("base", base), ("trial", ROOT)]:
                compile_core(label, source, source/"vendor/src/screen.c")
            print("PTY wall (median, p95) ms: 4468766 / trial, 100 pairs, median CPU and key echo")
            for n in (1, 10, 30):
                readers(["base", "trial"], n, range(6), 100, detail=True)
            return
        for label, source, screen in [("base", base, base), ("A", ROOT, base), ("AB", ROOT, ROOT)]:
            compile_core(label, source, screen/"vendor/src/screen.c")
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
            sandbox = blood(tmp, archives)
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


if __name__ == "__main__":
    main()
