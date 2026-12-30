#!/bin/bash
# check.sh [bundle | installed]: do Firefox's page tiles, drawn on the T2000, reach the Intel GPU (laptop panel) in time? ~15 s, installs nothing.
# Default: the build in build/nvplugin. Runs glsurf under Firefox's process name, because the driver picks the rule by name; 0 stale = good.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd); H=$ROOT/tools/nvffsurf; O=$ROOT/build/nvffsurf; B=${1:-$ROOT/build/nvplugin/NVMTLDriver.bundle}; mkdir -p "$O"; cd "$O"
xcrun clang -Wall -fobjc-arc -Wno-deprecated-declarations -framework Foundation -framework Metal -framework OpenGL -framework IOSurface "$H/glsurf.m" -o "Firefox GPU Helper"
clang -arch x86_64 -dynamiclib -fno-objc-arc -O1 -Wall "$H/trybundle.m" -framework Foundation -o trybundle.dylib; codesign -f -s - "Firefox GPU Helper" trybundle.dylib 2>/dev/null
[ "$B" = installed ] || { export TEXBUNDLE=$B DYLD_INSERT_LIBRARIES=$O/trybundle.dylib; }
rc=0; for load in 1 40; do r=0; ./"Firefox GPU Helper" 200 $load > run.txt 2>&1 || r=$?; grep -vE '^(nvk|nvrm)' run.txt || true; [ $r = 0 ] || rc=1; done
[ $rc = 0 ] && echo "OK: no stale tile" || echo "STALE TILES"; exit $rc
