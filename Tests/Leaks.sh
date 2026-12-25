#!/bin/bash
set -eu
make .build/stress .build/JTermChecks.app/Contents/MacOS/JTerm
leaks --atExit -- .build/stress
# LaunchServices registers the signed bundle before AppKit connects to App Intents.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
log="$work/lifecycle.log"
graph="$work/baseline.memgraph"
: >"$log"
open -n -g -W --env M4TERM_LEAK_CHECK=1 --env MallocStackLogging=1 \
    --stderr "$log" .build/JTermChecks.app &
launcher=$!
waitFor() {
    for i in {1..180}; do
        if grep -q "$1" "$log"; then return 0; fi
        kill -0 "$launcher" || break
        sleep 0.2
    done
    tail -20 "$log"
    exit 1
}
waitFor 'Starting baseline scan'
pid=$(awk '/^Starting baseline scan [0-9]+$/ {print $4}' "$log")
test -n "$pid"
leaks --noContent --outputGraph="$graph" "$pid" >.build/leaks-baseline.log 2>&1 || test "$?" = 1
test -s "$graph"
waitFor 'closed sessions released'
leaks --fullStacks --diffFrom="$graph" "$pid" >.build/leaks-change.log 2>&1 || test "$?" = 1
leaks --fullStacks "$pid" >.build/leaks-gui.log 2>&1 || test "$?" = 1
wait "$launcher"
cp "$log" .build/lifecycle.log
grep -E 'leaks for|^STACK OF|new leaks' .build/leaks-{baseline,change,gui}.log
grep -q ' 0 leaks for 0 total leaked bytes' .build/leaks-change.log
grep -q ' 0 leaks for 0 total leaked bytes' .build/leaks-gui.log
