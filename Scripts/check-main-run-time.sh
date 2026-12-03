#!/bin/bash
# Checks the main run's time budget (docs/comprehensive-tests.md): runs the main run of this
# package, prints its wall time and the 5 slowest suites (or processes), and exits non-zero when the
# wall time is over the budget (5 minutes) or the run failed. Build the tests first, so the time is
# the run's:
#   swift build --build-tests --package-path <package> --scratch-path <scratch>
#
# Usage: Scripts/check-main-run-time.sh <scratch-path> [log]
#   log: where the run's output goes (default <scratch-path>/main-run.log; with PARALLEL=1 a
#   directory, default <scratch-path>/main-run-logs).
# Env: BUDGET    seconds (default 300).
#      PARALLEL  1: time the parallel runner (Scripts/main-run/run.sh, which also takes PROCESSES)
#                instead of a plain `swift test`.
set -u
scratch=$1
budget=${BUDGET:-300}
here=$(cd "$(dirname "$0")/.." && pwd)

if [ "${PARALLEL:-}" = 1 ]; then
  log=${2:-$scratch/main-run-logs}
  start=$(date +%s)
  SCRATCH=$scratch "$here/Scripts/main-run/run.sh" "$log" > "$log.out" 2>&1
  code=$?
  wall=$(( $(date +%s) - start ))
  echo "Scripts/main-run/run.sh exit $code, wall $wall s (budget $budget s); logs $log, output $log.out"
  grep -a -E '^main run: |^exactly once: |^exactly-once check' "$log.out"
  echo "5 slowest processes:"
  grep -a -E '^  (lane|serial)' "$log.out" | sed -E 's/^ +([^ ]+) +([^ ]+) +exit +([0-9]+) +([0-9]+) s wall.*/\4 \2 (exit \3)/' \
    | sort -rn | head -5 | sed 's/^/  /'
  grep -a -E '^(FAILED|MISSING|REPEATED|UNEXPECTED|NO RESULT FILE|process .* exited)' "$log.out"
else
  log=${2:-$scratch/main-run.log}
  start=$(date +%s)
  swift test --package-path "$here" --scratch-path "$scratch" > "$log" 2>&1
  code=$?
  wall=$(( $(date +%s) - start ))

  echo "swift test exit $code, wall $wall s (budget $budget s); log $log"
  grep -a -E 'Test run with' "$log"
  echo "5 slowest suites (a world suite's time includes its wait for the world gate):"
  grep -a -E 'Suite .* (passed|failed) after [0-9.]+ seconds' "$log" \
    | sed -E 's/.*Suite (.*) (passed|failed) after ([0-9.]+) seconds.*/\3 \1 (\2)/' \
    | sort -rn | head -5 | sed 's/^/  /'
  echo "skipped (comprehensive and other gated tests): $(grep -a -c -E 'Test .* skipped' "$log")"
fi

if [ "$wall" -gt "$budget" ]; then
  echo "OVER BUDGET: $wall s > $budget s" >&2
  exit 1
fi
if [ $code -ne 0 ]; then
  echo "the run failed (exit $code)" >&2
  exit $code
fi
echo "within budget"
