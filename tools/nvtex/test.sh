#!/bin/bash
# [V=1] test.sh [bundle, default build/nvtex/NVMTLDriver.bundle | installed]: every pixel format (read, write, render), texture type, sampling and
# gather form and mip-level write on the T2000, against the Intel GPU. The bundle is loaded into the test processes only. ~1 minute.
# V=1 also lists the differences that are expected (formats Intel lacks, Intel bugs, sRGB writes that Intel loses too).
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd); B=${1:-$ROOT/build/nvtex/NVMTLDriver.bundle}; T=$ROOT/build/nvtex/test; mkdir -p "$T"; cd "$T" || exit 2; rm -f *.txt *.log
for f in formats ops mipwrite; do clang -fobjc-arc -O1 -w "$ROOT/tools/nvtex/$f.m" -framework Metal -framework Foundation -framework IOSurface -framework IOKit -o $f || exit 2; done
# <test> <gpu> <first> <end>: Metal aborts the process on a format the GPU lacks, so go on with the case after it
cases() { local i=$3 o=$1-$2-$3.txt rc last; : > "$o"
  while [ "$i" -lt "$4" ]; do { ./$1 $2 $i $4 >> "$o"; } 2>/dev/null; rc=$?; tail -1 "$o" | grep -q DONE && break
    last=$(grep -o 'BEGIN [0-9]*' "$o" | tail -1 | cut -d' ' -f2); echo " CRASH rc=$rc" >> "$o"; [ -z "$last" ] && break; i=$((last+1)); done; }
R=$ROOT/build/nvtex/ref-$(cat "$ROOT"/tools/nvtex/{formats,ops,mipwrite}.m "$0" | shasum | cut -c1-12)-$(sw_vers -buildVersion)   # the Intel results, kept
[ -d "$R" ] && cp "$R"/*.txt .
for g in intel nvidia; do
  [ $g = intel ] && [ -d "$R" ] && continue
  [ $g = nvidia ] && { export NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH=$T/plugin.log NVMTL_NO_FAILED_AIR=1; [ "$B" = installed ] || export TEXBUNDLE=$B; }
  # the Intel GPU gets one process at a time: several at once ended in a kernel panic of Apple's Intel driver (2026-12-25)
  j() { if [ $g = intel ]; then "$@"; else "$@" & fi; }; mip() { ./mipwrite $g $1 3 > mipwrite-$g-$1.txt 2>/dev/null; }
  j cases formats $g 0 75; j cases formats $g 75 150; j cases formats $g 150 217; j cases ops $g 0 35; j cases ops $g 35 119; wait
  for p in 0 1 2; do j mip $p; done; wait
  [ $g = intel ] && { rm -rf "$R.part"; mkdir "$R.part"; cp ./*-intel-*.txt "$R.part/"; mv "$R.part" "$R"; }
done
rc=0; python3 -I "$ROOT/tools/nvtex/compare.py" "$T" ${V:+-v} || rc=1
for g in intel nvidia; do echo "mip-level writes $g: $(cat mipwrite-$g-?.txt | awk '/^part/{ok+=$3; bad+=$5} END{print ok" ok, "bad" FAILED"}')"; done
grep -q ' [1-9][0-9]* FAILED' mipwrite-nvidia-?.txt && { grep -h '^\[\|^FAIL\|FAIL ' mipwrite-nvidia-?.txt | grep -v '^part' | cut -c1-170 | head -12; rc=1; }
grep -iE '[^e]fault|device.lost|fence.*(timed|lost)|hung' plugin.log | head -5; exit $rc
