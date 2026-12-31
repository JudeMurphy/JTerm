"""A failed signature or architecture check must preserve the installed helpers. A good one hardens them."""
from itertools import product
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

with tempfile.TemporaryDirectory(dir=".build") as folder:
    work = Path(folder).resolve()
    build = work / ".build"
    build.mkdir()
    shutil.copy("Makefile", work)
    (work / "Tools").mkdir()
    shutil.copy("Tools/dyld-ro.plist", work / "Tools")
    (work / "rust-toolchain.toml").touch()
    # Reuse two small real slices for both packages. Isolate the recipe from Cargo.
    (work / "cargo").symlink_to("/usr/bin/true")
    for arch in ("aarch64", "x86_64"):
        name = "jterm-exec-" + arch
        shutil.copy(Path(".build") / name, build / name)
        release = build / "jobs" / (arch + "-apple-darwin") / "release"
        release.mkdir(parents=True)
        (release / "jterm-jobs").symlink_to(build / name)

    signer = work / "codesign"
    signer.write_text("""#!/bin/sh
set -eu
if [ -n "$THIN" ]; then
    if [ "$1" = --force ]; then
        for output in "$@"; do :; done
        /usr/bin/lipo "$output" -thin "$THIN" -output "$output.single"
        mv "$output.single" "$output"
        echo 'simulated missing slice' >&2
    fi
elif [ "$1" = --verify ]; then
    echo 'simulated verification failure' >&2
    exit 42
fi
exec /usr/bin/codesign "$@"
""")
    signer.chmod(0o700)
    replaced = []
    for name, arch in product(("jterm-exec", "jterm-jobs"), ("", "arm64", "x86_64")):
        live = build / name
        live.write_bytes(b"previous release")
        os.utime(live, (1, 1))
        old = live.stat().st_ino
        result = subprocess.run(
            ["/usr/bin/make", "-s", "JOBS_SOURCE=Makefile", ".build/" + name],
            cwd=work, env={"PATH": f"{work}:/usr/bin:/bin", "THIN": arch}, capture_output=True, text=True)
        marker = "simulated missing slice" if arch else "simulated verification failure"
        assert result.returncode and marker in result.stderr, result
        assert not list(build.glob(".helper.*"))
        if not live.exists() or live.stat().st_ino != old or live.read_bytes() != b"previous release":
            replaced.append((name, arch or "signature"))
    assert not replaced, f"verification failure replaced {replaced}"
    signer.unlink()
    for name in ("jterm-exec", "jterm-jobs"):
        subprocess.run(["/usr/bin/make", "-s", "JOBS_SOURCE=Makefile", ".build/" + name],
                       cwd=work, env={"PATH": f"{work}:/usr/bin:/bin"}, check=True)
        for arch in ("arm64", "x86_64"):
            signed = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "-a", arch, build / name],
                                    capture_output=True, text=True, check=True).stdout
            assert "hardened-process.dyld-ro" in signed, f"{name} {arch}: the loader's memory stays writable"
    print("Both helpers survived failed signature checks and missing slices, and are hardened.")
