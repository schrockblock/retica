#!/bin/bash
# Run the interface transition matrix's suites (InterfaceTransitionMatrixTests.swift) as separate
# processes, at most PROCESSES at a time, each running WORKERS cases at once. One log per suite,
# `<log-dir>/<Suite>.log`, which failures.py and compare-runs.py read. Build the tests first:
#   swift build --build-tests --package-path <package> --scratch-path <scratch>
#
# Usage: Scripts/transition-matrix/run.sh <log-dir> [suite ...]
#   With no suites, every matrix suite runs. A suite argument is a suite name or the name of a first
#   medium's suites without the part (InterfaceTransitionsFromHub runs its Online, Asleep and Off).
# Env: SCRATCH  the build's --scratch-path (default: <package>/.build)
#      PROCESSES suites at once (default 9); WORKERS cases at once per suite (default 6).
#      T8_ONLY and any mutation switch pass through to the tests.
# The matrix suites are comprehensive (docs/comprehensive-tests.md): this script sets
# RETICA_COMPREHENSIVE=1, without which a plain run skips them. Scripts/comprehensive/run.sh runs them
# with every other comprehensive suite.
set -u
export RETICA_COMPREHENSIVE=1
dir=$1
shift
here=$(cd "$(dirname "$0")/../.." && pwd)
scratch=${SCRATCH:-$here/.build}
processes=${PROCESSES:-9}
workers=${WORKERS:-6}
media=(Hub Uplink LAN TCPServer BLE Meshtastic RNode MeshCore)
parts=(Online Asleep Off)
all=()
for medium in "${media[@]}"; do
  for part in "${parts[@]}"; do all+=("InterfaceTransitionsFrom$medium$part"); done
done
for part in "${parts[@]}"; do all+=("InterfaceTransitionsChangeNetwork$part"); done
all+=(InterfaceTransitionMatrixTests)

suites=()
if [ $# -eq 0 ]; then
  suites=("${all[@]}")
else
  for arg in "$@"; do
    matched=0
    for suite in "${all[@]}"; do
      if [ "$suite" = "$arg" ] || [ "$suite" = "${arg}Online" ] || [ "$suite" = "${arg}Asleep" ] || [ "$suite" = "${arg}Off" ]; then
        suites+=("$suite")
        matched=1
      fi
    done
    if [ $matched -eq 0 ]; then echo "no matrix suite is named $arg" >&2; exit 2; fi
  done
fi

mkdir -p "$dir"
developer=$(xcode-select -p)
helper=$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper
bundle=$scratch/debug/ReTiCANodeTests.xctest/Contents/MacOS/ReTiCANodeTests
export DYLD_FRAMEWORK_PATH=$developer/Platforms/MacOSX.platform/Developer/Library/Frameworks
export DYLD_LIBRARY_PATH=$developer/Platforms/MacOSX.platform/Developer/usr/lib
if [ ! -x "$bundle" ]; then echo "no test bundle at $bundle: build the tests first" >&2; exit 2; fi

start=$(date +%s)
for suite in "${suites[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge "$processes" ]; do sleep 5; done
  ( s=$(date +%s)
    "$helper" --test-bundle-path "$bundle" --filter "ReTiCANodeTests\.$suite/" "$bundle" --testing-library swift-testing \
       --experimental-maximum-parallelization-width "$workers" > "$dir/$suite.log" 2>&1
    echo "exit $? wall $(( $(date +%s) - s )) s" >> "$dir/$suite.log" ) &
done
wait
echo "all done in $(( $(date +%s) - start )) s"
for suite in "${suites[@]}"; do
  echo "$suite: $(grep -E 'Test run with' "$dir/$suite.log" | tail -1) $(tail -1 "$dir/$suite.log")"
done
