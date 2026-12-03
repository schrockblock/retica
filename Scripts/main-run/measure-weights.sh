#!/bin/bash
# Regenerates Scripts/main-run/weights.txt, the cost of each unit of the main run (a top-level
# suite, or one test outside any suite) that Scripts/main-run/run.sh balances its lanes by. Run it
# on a quiet machine after a build:
#   swift build --build-tests --package-path <package> --scratch-path <scratch>
#
#   1. Every unit alone in a process of its own, AT_ONCE at a time, recording its CPU (user + sys).
#      This is Scripts/main-run/run.sh with PROCESSES=0, so the exactly-once check runs too.
#   2. Every test bundle whole in one process, one bundle at a time, recording its CPU.
#   3. mainrun.py weights: from each unit's CPU it takes off its target's median (most of which is
#      the cost of starting a process), then scales the target's units so that they add up to the
#      bundle's CPU in step 2. Alone, a unit's tests do not share the warm-up a bundle pays once,
#      and some spend CPU waiting that they do not spend beside others; so step 1 gives the
#      relative costs within a bundle and step 2 the bundle's total.
#
# Usage: Scripts/main-run/measure-weights.sh <log-dir> [weights-file]
#   weights-file: where to write (default Scripts/main-run/weights.txt).
# Env: SCRATCH  the build's --scratch-path (default: <package>/.build)
#      AT_ONCE  units at once in step 1 (default 4, the performance cores of the Mac it was written on)
#      REUSE    1: skip step 1 and reuse the unit logs already in <log-dir>
set -u
dir=$1
here=$(cd "$(dirname "$0")/../.." && pwd)
out=${2:-$here/Scripts/main-run/weights.txt}
scratch=${SCRATCH:-$here/.build}
load_start=$(sysctl -n vm.loadavg)
if [ "${REUSE:-}" != 1 ]; then
  PROCESSES=0 AT_ONCE=${AT_ONCE:-4} "$here/Scripts/main-run/run.sh" "$dir" > "$dir.units.out" 2>&1
  echo "units alone: exit $?; $(grep -a -E '^main run: |^exactly-once' "$dir.units.out" | tr '\n' ' ')"
fi

unset RETICA_COMPREHENSIVE
developer=$(xcode-select -p)
helper=$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper
export DYLD_FRAMEWORK_PATH=$developer/Platforms/MacOSX.platform/Developer/Library/Frameworks
export DYLD_LIBRARY_PATH=$developer/Platforms/MacOSX.platform/Developer/usr/lib
for target in ReTiCANodeTests ReTiCATransportTests ReTiCAInterfacesTests ReTiCATests \
    ReTiCAKeychainTests ReTiCAWriterRaceTests; do
  bundle=$scratch/debug/$target.xctest/Contents/MacOS/$target
  s=$(date +%s)
  TIMEFORMAT='user %U sys %S'
  { time "$helper" --test-bundle-path "$bundle" "$bundle" --testing-library swift-testing \
      > "$dir/whole-$target.log" 2>&1 ; } 2> "$dir/whole-$target.time"
  echo "exit $? wall $(( $(date +%s) - s )) s cpu: $(tail -1 "$dir/whole-$target.time")" >> "$dir/whole-$target.log"
  rm -f "$dir/whole-$target.time"
  echo "$target whole: $(tail -1 "$dir/whole-$target.log")"
done

{
  echo "# The CPU seconds each unit of the main run costs, for Scripts/main-run/run.sh to balance by"
  echo "# (debug build). Regenerate: Scripts/main-run/measure-weights.sh <log-dir>"
  echo "# Measured $(date '+%Y-%m-%d') at $(git -C "$here" rev-parse --short HEAD), load $load_start before, $(sysctl -n vm.loadavg) after."
  python3 "$here/Scripts/main-run/mainrun.py" weights "$dir"
} > "$out"
echo "wrote $out ($(grep -c -v '^#' "$out") units)"
