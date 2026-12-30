#!/bin/bash
# test.sh [bundle | installed]: checks a driver build (default build/nvplugin/NVMTLDriver.bundle) against the Intel GPU, in test processes only.
# The suites run ONE AFTER ANOTHER on purpose: they also use the Intel GPU, and three at once ended in a kernel panic of Apple's Intel driver
# (2026-12-25). The Intel results are kept (build/*/ref-*), so later runs hardly touch that GPU. Plug the charger in. All passed: install.sh accepts it.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd); O=$ROOT/build/nvplugin; B=${1:-$O/NVMTLDriver.bundle}; rc=0
pmset -g batt | grep -q "AC Power" || { [ "${ON_BATTERY:-0}" = 1 ] || { echo "STOP: on battery; plug the charger in (ON_BATTERY=1 runs it anyway)"; exit 2; }; }
step() { local n=$1 t=$(date +%s); shift; echo "== $n"; "$@" || { rc=1; echo "   $n: FAILED"; }; echo "   $(( $(date +%s) - t )) s"; }
step "attachments"  "$ROOT/tools/nvpass/gapcmp.sh" "$B"
step "tessellation" "$ROOT/tools/nvtess/test.sh" "$B"
step "textures"     "$ROOT/tools/nvtex/test.sh" "$B"
[ $rc = 0 ] && [ "$B" = "$O/NVMTLDriver.bundle" ] && cp "$O/built" "$O/tested"
[ $rc = 0 ] && echo "all like Intel" || echo "FAILED"; exit $rc
