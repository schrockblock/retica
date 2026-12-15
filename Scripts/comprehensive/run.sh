#!/bin/bash
# The comprehensive scenario run (docs/comprehensive-tests.md): every suite that holds a test
# carrying `.comprehensive`, each as its own process, at most PROCESSES at a time (ruling S35), with
# RETICA_COMPREHENSIVE=1 so the gated tests run. One log per suite, `<log-dir>/<Suite>.log`; the
# matrix tools read the same directory (Scripts/transition-matrix/failures.py, compare-runs.py).
# Build the tests first:
#   swift build --build-tests --package-path <package> --scratch-path <scratch>
#
# Usage: Scripts/comprehensive/run.sh <log-dir> [suite ...]
#   With no suites, every comprehensive suite runs, the longest first.
#   A suite of a mixed suite (some tests kept in the main run) runs whole: its main-run tests run
#   again here.
# Env: SCRATCH  the build's --scratch-path (default: <package>/.build)
#      PROCESSES suites at once (default 9); WORKERS matrix cases at once per matrix suite (default 6,
#      the configuration the matrix's CELL lines were measured repeatable in).
#      T8_ONLY and any mutation switch pass through to the tests.
set -u
dir=$1
shift
here=$(cd "$(dirname "$0")/../.." && pwd)
scratch=${SCRATCH:-$here/.build}
processes=${PROCESSES:-9}
workers=${WORKERS:-6}
export RETICA_COMPREHENSIVE=1

matrix=()
for medium in Hub Uplink LAN TCPServer BLE Meshtastic RNode MeshCore; do
  for part in Online Asleep Off; do matrix+=("InterfaceTransitionsFrom$medium$part"); done
done
for part in Online Asleep Off; do matrix+=("InterfaceTransitionsChangeNetwork$part"); done
# The suites whose tests are all, or partly, comprehensive (ReTiCANodeTests).
# The two longest go before the matrix (serial: about 900 s and 380 s), the rest after it.
first=(SplitResponseScenarioTests MessageSizeBoundaryOfflineTests)
others=(
  InterfaceSwitchingTests MessageSizeBoundaryTests HubFaultTests
  MessageSizeBoundaryRadioTests ProductionTopologyTests KeyAgeAndUptimeTests
  MessageSizeLadderTests MessageSizeBoundaryPushTests HalfOpenDeliveryLinkScenarioTests
  PropagationSyncLinkTests SendAfterFailureTests AnnounceRateScenarioTests PushedLinkRequestTests
  SilentReceiverMidTransferTests RelaunchRestoredRouteScenarioTests InterfaceTransitionMatrixTests
  WorldDeterminismTests PushedDeliveryTests MessagingWorldMediaTests InterfaceSwitchingHarnessTests
  MessagingIntegrationTests AnnounceAndPathIntegrationTests RestartIntegrationTests
  SplitDeliveryCancelledBetweenSegmentsTests
)
# Slow unit suites in other test bundles, gated by the user's decision of 2026-11-30: `<Bundle>:<Suite>`.
units=(ReTiCAInterfacesTests:FCBDriverAdapterCBMTests ReTiCATransportTests:ResourcePreparationOffMainTests)
all=("${first[@]}" "${matrix[@]}" "${others[@]}" "${units[@]}")

suites=()
if [ $# -eq 0 ]; then
  suites=("${all[@]}")
else
  for arg in "$@"; do
    matched=0
    for suite in "${all[@]}"; do
      name=${suite#*:}
      if [ "$name" = "$arg" ] || [ "$name" = "${arg}Online" ] || [ "$name" = "${arg}Asleep" ] || [ "$name" = "${arg}Off" ]; then
        suites+=("$suite")
        matched=1
      fi
    done
    if [ $matched -eq 0 ]; then echo "no comprehensive suite is named $arg" >&2; exit 2; fi
  done
fi

mkdir -p "$dir"
developer=$(xcode-select -p)
helper=$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper
export DYLD_FRAMEWORK_PATH=$developer/Platforms/MacOSX.platform/Developer/Library/Frameworks
export DYLD_LIBRARY_PATH=$developer/Platforms/MacOSX.platform/Developer/usr/lib
for target in ReTiCANodeTests ReTiCAInterfacesTests ReTiCATransportTests; do
  bundle=$scratch/debug/$target.xctest/Contents/MacOS/$target
  if [ ! -x "$bundle" ]; then echo "no test bundle at $bundle: build the tests first" >&2; exit 2; fi
done

start=$(date +%s)
for entry in "${suites[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge "$processes" ]; do sleep 5; done
  suite=${entry#*:}
  target=ReTiCANodeTests
  case $entry in *:*) target=${entry%%:*} ;; esac
  bundle=$scratch/debug/$target.xctest/Contents/MacOS/$target
  width=()
  case $suite in InterfaceTransitions*) width=(--experimental-maximum-parallelization-width "$workers") ;; esac
  ( s=$(date +%s)
    "$helper" --test-bundle-path "$bundle" --filter "$target\.$suite/" "$bundle" --testing-library swift-testing \
       ${width[@]+"${width[@]}"} > "$dir/$suite.log" 2>&1
    echo "exit $? wall $(( $(date +%s) - s )) s" >> "$dir/$suite.log" ) &
done
wait
echo "all done in $(( $(date +%s) - start )) s"
for entry in "${suites[@]}"; do
  suite=${entry#*:}
  echo "$suite: $(grep -a -E 'Test run with' "$dir/$suite.log" | tail -1) $(tail -1 "$dir/$suite.log")"
done
