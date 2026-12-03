#!/bin/bash
# The main run (the tests a plain `swift test` runs, RETICA_COMPREHENSIVE unset) over several
# processes at once, every test exactly once (docs/comprehensive-tests.md, "How to run it").
# Build the tests first:
#   swift build --build-tests --package-path <package> --scratch-path <scratch>
#
# Usage: Scripts/main-run/run.sh <log-dir>
#   1. Lists every test (`swift test list`) into <log-dir>/list.txt.
#   2. Splits them into units (a top-level suite, or one test outside any suite) and the units
#      into PROCESSES lanes, balanced by the CPU each unit took alone (Scripts/main-run/weights.txt;
#      mainrun.py plan). A lane runs one process per test target it holds, one after another;
#      the suites that build worlds (`.worldExclusive`) get processes of their own, apart from
#      unit tests (a TestStore made before a world can turn its main serial executor off).
#   3. Runs the lanes at once, then the serial tier alone, one process at a time: the wall-clock
#      benchmarks, one load-sensitive suite, the rest of the interfaces bundle (its real-socket
#      tests) and ReTiCAWriterRaceTests (mainrun.py, SERIAL_UNITS and SERIAL_TARGETS).
#   4. Checks that every test in list.txt was reported, run or skipped, exactly once, and prints
#      each process's times and every failed test (mainrun.py check) into <log-dir>/summary.txt.
#   One log and one xUnit file per process, `<log-dir>/<job>.log` and `.xml`; each log ends with
#   `exit <code> wall <s> s cpu: user <s> sys <s>`. The plan is in <log-dir>/plan.
# Exit: 0 when every process passed and every test ran or was skipped exactly once; 1 when a
#   process or a test failed; 2 when the exactly-once check failed, or before running anything.
# Env: SCRATCH   the build's --scratch-path (default: <package>/.build)
#      PROCESSES lanes (default 6, measured best of 4, 6 and 8 on this Mac's 4 performance and 4
#                efficiency cores). 0: every unit in a process of its own, AT_ONCE at a time
#                (what Scripts/main-run/measure-weights.sh does)
#      AT_ONCE   lanes running at once (default PROCESSES)
#      WEIGHTS   the weights file (default Scripts/main-run/weights.txt)
#      PLAN      run this existing plan directory (jobs.txt and filters) instead of making one
set -u
dir=$1
here=$(cd "$(dirname "$0")/../.." && pwd)
scratch=${SCRATCH:-$here/.build}
processes=${PROCESSES:-6}
at_once=${AT_ONCE:-$processes}
weights=${WEIGHTS:-$here/Scripts/main-run/weights.txt}
targets="ReTiCATests ReTiCAInterfacesTests ReTiCAWriterRaceTests ReTiCATransportTests ReTiCANodeTests ReTiCAKeychainTests"
unset RETICA_COMPREHENSIVE

mkdir -p "$dir"
developer=$(xcode-select -p)
helper=$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper
export DYLD_FRAMEWORK_PATH=$developer/Platforms/MacOSX.platform/Developer/Library/Frameworks
export DYLD_LIBRARY_PATH=$developer/Platforms/MacOSX.platform/Developer/usr/lib
for target in $targets; do
  bundle=$scratch/debug/$target.xctest/Contents/MacOS/$target
  if [ ! -x "$bundle" ]; then echo "no test bundle at $bundle: build the tests first" >&2; exit 2; fi
done

start=$(date +%s)
load_start=$(sysctl -n vm.loadavg)
if ! swift test list --skip-build --package-path "$here" --scratch-path "$scratch" > "$dir/list.txt" 2> "$dir/list.err"; then
  echo "swift test list failed (see $dir/list.err)" >&2
  exit 2
fi
if [ -n "${PLAN:-}" ]; then
  if [ "$PLAN" != "$dir/plan" ]; then rm -rf "$dir/plan"; cp -R "$PLAN" "$dir/plan"; fi
  echo "plan: $PLAN"
else
  rm -rf "$dir/plan"
  python3 "$here/Scripts/main-run/mainrun.py" plan "$dir/list.txt" "$weights" "$here/Tests" \
    "$processes" "$dir/plan" || exit 2
fi

# run_job <job> <target>: one process of one bundle, given the job's filters.
run_job() {
  local job=$1 target=$2 s code filters=() line
  local bundle=$scratch/debug/$target.xctest/Contents/MacOS/$target
  while IFS= read -r line; do filters+=(--filter "$line"); done < "$dir/plan/$job.filters"
  rm -f "$dir/$job.xml"
  s=$(date +%s)
  local TIMEFORMAT='user %U sys %S'
  { time "$helper" --test-bundle-path "$bundle" ${filters[@]+"${filters[@]}"} "$bundle" \
      --testing-library swift-testing --xunit-output "$dir/$job.xml" > "$dir/$job.log" 2>&1 ; } \
    2> "$dir/$job.time"
  code=$?
  echo "exit $code wall $(( $(date +%s) - s )) s cpu: $(tail -1 "$dir/$job.time")" >> "$dir/$job.log"
  rm -f "$dir/$job.time"
  return $code
}

# run_lane <lane>: the lane's jobs, one after another.
run_lane() {
  local lane job target rest
  while read -r lane job target rest; do
    if [ "$lane" = "$1" ]; then run_job "$job" "$target"; fi
  done < "$dir/plan/jobs.txt"
}

lanes=$(cut -d ' ' -f 1 "$dir/plan/jobs.txt" | grep -v '^serial$' | awk '!seen[$0]++')
for lane in $lanes; do
  while [ "$(jobs -rp | wc -l)" -ge "$at_once" ]; do sleep 0.2; done
  run_lane "$lane" &
done
wait
parallel_end=$(date +%s)
run_lane serial
end=$(date +%s)

echo "main run: $(( end - start )) s wall (lanes $(( parallel_end - start )) s, serial tier $(( end - parallel_end )) s)," \
  "$(echo "$lanes" | wc -w | tr -d ' ') lanes; load before $load_start, after $(sysctl -n vm.loadavg)" \
  | tee "$dir/summary.txt"
python3 "$here/Scripts/main-run/mainrun.py" check "$dir/list.txt" "$dir" | tee -a "$dir/summary.txt"
checked=${PIPESTATUS[0]}
failed=0
while read -r lane job target rest; do
  code=$(tail -1 "$dir/$job.log" 2> /dev/null | sed -E 's/^exit ([0-9]+) .*/\1/')
  if [ "$code" != 0 ]; then
    echo "process $job exited ${code:-without a result}" | tee -a "$dir/summary.txt"
    failed=1
  fi
done < "$dir/plan/jobs.txt"
if [ "$checked" = 2 ]; then echo "main run FAILED the exactly-once check" | tee -a "$dir/summary.txt"; exit 2; fi
if [ "$checked" != 0 ] || [ $failed != 0 ]; then echo "main run FAILED" | tee -a "$dir/summary.txt"; exit 1; fi
echo "main run passed" | tee -a "$dir/summary.txt"
