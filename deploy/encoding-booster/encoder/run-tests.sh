#!/bin/sh
# Run every test of a compiled Go test binary, each in its own process.
# The encoder tests replace PATH and http.DefaultClient, so they cannot share a
# process with t.Parallel. Separate processes keep them isolated.
set -eu

export binary=${1:?Usage: run-tests.sh TEST_BINARY [PROCESSES]}
processes=${2:-$(nproc)}
logs=$(mktemp -d)
export logs
trap 'rm -rf "$logs"' EXIT

# Start with the longest test, so it does not run alone at the end.
longest=TestSparseVideoAudioChunksRemainIntact
"$binary" -test.list '.*' | grep -E '^(Test|Example|Fuzz)' >"$logs/tests"
[ -s "$logs/tests" ] || { echo 'No tests found' >&2; exit 1; }

failed=false
{ grep -x "$longest" "$logs/tests" || true; grep -vx "$longest" "$logs/tests"; } |
  xargs -P "$processes" -I '{}' sh -c \
    '"$binary" -test.v -test.run "^$1\$" >"$logs/$1.log" 2>&1' run-test '{}' || failed=true

cat "$logs"/*.log
expected=$(wc -l <"$logs/tests")
finished=$(cat "$logs"/*.log | grep -cE '^--- (PASS|SKIP): ')
printf 'Finished %s of %s tests in %s processes\n' "$finished" "$expected" "$processes"
[ "$failed" = false ] && [ "$finished" -eq "$expected" ]
