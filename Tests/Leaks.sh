#!/bin/bash
set -eu
make .build/stress .build/JTermChecks.app/Contents/MacOS/JTerm
leaks --atExit -- .build/stress
M4TERM_LEAK_CHECK=1 MallocStackLogging=1 .build/JTermChecks.app/Contents/MacOS/JTerm >.build/lifecycle.log 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
waitFor() {
    for i in {1..180}; do
        if grep -q "$1" .build/lifecycle.log; then return 0; fi
        kill -0 "$pid" || break
        sleep 0.2
    done
    tail -20 .build/lifecycle.log
    exit 1
}
waitFor 'Starting baseline scan'
graph="$(mktemp -d)/baseline.memgraph"
leaks --noContent --outputGraph="$graph" "$pid" >.build/leaks-baseline.log 2>&1 || test "$?" = 1
test -s "$graph"
waitFor 'closed sessions released'
leaks --fullStacks --diffFrom="$graph" "$pid" >.build/leaks-change.log 2>&1 || test "$?" = 1
rm "$graph"
rmdir "$(dirname "$graph")"
leaks --fullStacks "$pid" >.build/leaks-gui.log 2>&1 || test "$?" = 1
grep -E 'leaks for|^STACK OF|new leaks' .build/leaks-{baseline,change,gui}.log
grep -q ' 0 leaks for 0 total leaked bytes' .build/leaks-gui.log
