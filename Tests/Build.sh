#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R Makefile *.c *.h *.m *.metal Engine.rs rust-toolchain.toml Info.plist JTerm.icns JTerm.sdef vendor Tools Tests Benchmarks "$work/"
cd "$work"

# A default build includes both command-line helpers from a clean tree.
make -n > default-build.log
grep -F 'lipo .build/jterm-exec -verify_arch arm64' default-build.log
grep -F 'lipo .build/jterm-jobs -verify_arch arm64' default-build.log

# Reproduce the denied output path without changing macOS privacy settings.
cat > check-output <<'SH'
for arg do
    case "$arg" in
        */MacOS/*) echo "Direct link inside an app: $arg" >&2; exit 1 ;;
    esac
done
exec /usr/bin/clang "$@"
SH

targets=(all .build/JTermChecks.app/Contents/MacOS/JTerm)
make -j4 CC='sh check-output' "${targets[@]}" test .build/throughput .build/compare
printf '\n// Rebuild test\n' >> Grid.metal
make -j4 -W Grid.metal CC='sh check-output' "${targets[@]}"
for app in .build/JTerm{,Checks}.app; do
    codesign --verify --strict --all-architectures "$app"
    lipo "$app/Contents/MacOS/JTerm" -verify_arch arm64
    lipo "$app/Contents/MacOS/JTerm" -verify_arch x86_64
    cmp Grid.metal "$app/Contents/Resources/Grid.metal"
done

# The universal check must also reject a binary missing either slice.
for arch in arm64 x86_64; do
    lipo .build/jterm-exec -thin "$arch" -output thin
    if lipo thin -verify_arch arm64 && lipo thin -verify_arch x86_64; then
        echo "Accepted $arch alone" >&2
        exit 1
    fi
done

cp -R .build/JTerm.app previous
echo 0000000000000000000000000000000000000000 > .signing-identity
if make -W .signing-identity all >signing.log 2>&1; then
    echo "Build ignored an unavailable signing identity" >&2
    exit 1
fi
diff -r previous .build/JTerm.app
echo - > .signing-identity
printf 'invalid\n' > Info.plist
if make -W Info.plist all >failure.log 2>&1; then
    echo "Build accepted a broken Info.plist" >&2
    exit 1
fi
diff -r previous .build/JTerm.app
test -z "$(find .build -name 'package.*' -type d)"
echo "Parallel build, bundle replacement and failed rebuild checks passed."
