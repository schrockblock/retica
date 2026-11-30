#!/bin/bash
# Checks the main run's time budget (docs/comprehensive-tests.md): runs a plain `swift test` of this
# package, prints its wall time and the 5 slowest suites, and exits non-zero when the wall time is
# over the budget (5 minutes) or the run failed. Build the tests first, so the time is the run's:
#   swift build --build-tests --package-path <package> --scratch-path <scratch>
#
# Usage: Scripts/check-main-run-time.sh <scratch-path> [log]
#   log: where the run's output goes (default <scratch-path>/main-run.log).
# Env: BUDGET  seconds (default 300).
set -u
scratch=$1
log=${2:-$scratch/main-run.log}
budget=${BUDGET:-300}
here=$(cd "$(dirname "$0")/.." && pwd)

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

if [ "$wall" -gt "$budget" ]; then
  echo "OVER BUDGET: $wall s > $budget s" >&2
  exit 1
fi
if [ $code -ne 0 ]; then
  echo "the run failed (exit $code)" >&2
  exit $code
fi
echo "within budget"
