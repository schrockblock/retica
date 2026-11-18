#!/bin/bash
# Runs every live suite against the reference implementation, with one Python for all of them.
#
#   Scripts/run-live-tests.sh <path to the rns-latest env's python>
#   e.g. Scripts/run-live-tests.sh /Users/ell/opt/anaconda3/envs/rns-latest/bin/python
#
# Every suite gated on a RETICA_LIVE_*_PYTHON variable runs (stamps, ratchets, authenticated PN sync,
# tunnel synthesis, Channel/Buffer, the messaging ladder, quiet announces against an rns-push hub, which
# also needs the rns-push checkout at RNS_PUSH_PATH, default /Users/ell/development/python/rns-push).
# RETICA_REFERENCE_PYTHON is exported too, for
# anything under the filter that reads it (the cross-validation suites that use it are not named Live*
# and run in the ordinary `swift test`). Suites that need hardware or a second host stay skipped: this
# script does not set RETICA_LIVE_HOST/PORT, RETICA_LIVE_PROBE or the RETICA_LIVE_AUTO_* variables.
#
# Live suites use real time and fixed or random loopback ports, so they run one at a time
# (--no-parallel). Expect most of an hour. Reference logs land under /tmp/ReTiCA.
set -euo pipefail

if [ $# -ne 1 ] || [ ! -x "$1" ]; then
    echo "usage: $0 <path to the rns-latest env's python>" >&2
    exit 2
fi
python="$1"
"$python" -c 'import RNS, LXMF' || { echo "$python cannot import RNS and LXMF" >&2; exit 2; }

export RETICA_LIVE_STAMP_PYTHON="$python"
export RETICA_LIVE_PN_PYTHON="$python"
export RETICA_LIVE_TUNNEL_PYTHON="$python"
export RETICA_LIVE_CHANNEL_PYTHON="$python"
export RETICA_LIVE_MSG_PYTHON="$python"
export RETICA_LIVE_QUIET_PYTHON="$python"
export RETICA_REFERENCE_PYTHON="$python"

mkdir -p /tmp/ReTiCA
cd "$(dirname "$0")/.."
exec swift test --no-parallel --filter Live
