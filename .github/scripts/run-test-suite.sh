#!/usr/bin/env bash
# Run the complete ExUnit suite, or one of its two suites, in parallel processes.
# Each process has its own databases and temporary directory, so a test that needs
# exclusive access to global state only waits for tests in the same process.
set -euo pipefail

suite=${1:-all}
# The analytics tests take about a third of the time and mostly wait on ClickHouse.
analytics=test/mave_core/analytics
mapfile -t other < <(find test -name '*_test.exs' -not -path "$analytics/*" | sort)

# Idle Erlang schedulers otherwise spin on processors that another process needs.
export ELIXIR_ERL_OPTIONS="+sbwt none +sbwtdcpu none +sbwtdio none"
output=$(mktemp -d)
trap 'rm -rf "$output"' EXIT

names=() pids=()
start() {
  local name=$1
  shift
  mkdir "$output/$name"
  TMPDIR="$output/$name" \
    MAVE_TEST_POSTGRES_DATABASE="mave_core_test_$name" \
    MAVE_TEST_CLICKHOUSE_DATABASE="mave_metrics_test_$name" \
    mix test "$@" >"$output/$name.log" 2>&1 &
  names+=("$name")
  pids+=("$!")
}

case "$suite" in
  all | analytics | other) ;;
  *) printf 'Usage: run-test-suite.sh [all|analytics|other]\n' >&2; exit 2 ;;
esac
if [[ "$suite" != other ]]; then
  # CI runs this suite without FFmpeg and MinIO. Including integration tests makes
  # one that needs them fail there instead of being skipped.
  start analytics --include integration "$analytics"
fi
if [[ "$suite" != analytics ]]; then
  for partition in 1 2 3 4; do
    MIX_TEST_PARTITION=$partition start "other_$partition" --partitions 4 "${other[@]}"
  done
fi

failed=false
for index in "${!names[@]}"; do
  status=passed
  wait "${pids[$index]}" || status=failed
  printf '::group::%s %s\n' "${names[$index]}" "$status"
  cat "$output/${names[$index]}.log"
  printf '::endgroup::\n'
  if [[ "$status" = failed ]]; then
    failed=true
    printf '::error::Test process %s failed\n' "${names[$index]}"
    # Repeat the failures outside the collapsed group.
    sed -n '/^ *1) test /,$p' "$output/${names[$index]}.log"
  fi
done
[[ "$failed" = false ]]
