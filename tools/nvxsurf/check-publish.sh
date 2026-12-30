#!/bin/bash
# Exercise the exact simulator scheduler policy in a harness with a private test bundle.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=$ROOT/build/nvxsurf/checks
B=${1:-/Library/GPUBundles/NVMTLDriver.bundle}
B=$(cd "$B" && pwd)
codesign --verify --strict "$B"
mkdir -p "$OUT"
xcrun clang -fobjc-arc -framework Foundation -framework Metal -framework IOSurface -framework IOKit \
    "$ROOT/tools/nvxsurf/xsurf.m" -o "$OUT/xsurf"
codesign -f -s - "$OUT/xsurf"
export NVMTL_PROCESS_ENV=1 XSURF_CPU=1 NVMTL_NO_SURFACE_SHARE=1 XSURF_SCHEDULED=1 NVMTL_LOG_PATH="$OUT/checked.log"
unset NVMTL_SCHEDULE_AFTER_SURFACE_WRITES
xcrun clang -Wall -Wextra -Werror -fobjc-arc -framework Foundation -framework Metal -framework IOSurface -framework IOKit \
    "$ROOT/tools/nvxsurf/readmask.m" -o "$OUT/SimRenderServer"
codesign -f -s - "$OUT/SimRenderServer"
"$OUT/SimRenderServer" "$B"
for process in SimMetalHost 'SimMetalHost (iPhone 17 Pro: render-server)' SimRenderServer; do
    # getprogname() selects the default. Both processes are local test harnesses.
    cp "$OUT/xsurf" "$OUT/$process"
    for mode in draw blit; do
        echo "Test $process $mode"
        "$OUT/$process" 64 1206x2622 "$mode" "$B"
    done
done
