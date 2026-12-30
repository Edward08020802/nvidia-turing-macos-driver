#!/bin/bash
# test.sh [bundle, default build/nvtess/NVMTLDriver.bundle | installed]: compute stage-in and tessellation on the T2000 against the Intel GPU
# (stagein.m, tessdraw.m), and every shader program Transport Fever 2 has saved, built through its own MoltenVK (vkpipes.c). ~30 s.
# The bundle is loaded into the test processes only.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd); H=$ROOT/tools/nvtess; T=$ROOT/build/nvtess/test; B=${1:-$ROOT/build/nvtess/NVMTLDriver.bundle}; mkdir -p "$T"; cd "$T" || exit 2; rm -f *.txt *.raw
for t in stagein tessdraw; do clang -fobjc-arc -O1 -w $H/$t.m -framework Metal -framework Foundation -framework IOKit -o $t || exit 2; done
clang -arch x86_64 -O1 -w -I"$ROOT/ref/Vulkan-Headers/include" $H/vkpipes.c -o vkpipes && clang -arch x86_64 -dynamiclib -fobjc-arc -O1 -w $H/trydriver.m -framework Foundation -framework Metal -framework IOKit -o trydriver.dylib && codesign -f -s - trydriver.dylib 2>/dev/null
export NVMTL_NO_FAILED_AIR=1; INS=
[ "$B" = installed ] || { export TEXBUNDLE=$B; INS=$T/trydriver.dylib; }
R=$ROOT/build/nvtess/ref-$(cat $H/{stagein,tessdraw}.m | shasum | cut -c1-12)-$(sw_vers -buildVersion)   # the Intel results, kept
if [ -d "$R" ]; then cp "$R"/* .; else ./stagein intel > si.txt 2>/dev/null; ./tessdraw intel di.raw > di.txt 2>/dev/null; rm -rf "$R.part"; mkdir "$R.part"; cp si.txt di.raw di.txt "$R.part/"; mv "$R.part" "$R"; fi
./stagein nvidia > sn.txt 2>sn.err & ./tessdraw nvidia dn.raw > dn.txt 2>/dev/null &
S=$(ls -d "$HOME/Library/Application Support/Steam/userdata/"*/1066780/local/shader_cache 2>/dev/null | head -1); M="$HOME/Library/Application Support/Steam/steamapps/common/Transport Fever 2/libMoltenVK.dylib"
if [ -n "$S" ] && [ -f "$M" ]; then rm -rf progs; python3 -I $H/reflect.py "$S" progs >/dev/null; DYLD_INSERT_LIBRARIES=$INS ./vkpipes "$M" Quadro progs/*.txt > pn.txt 2>pn.err & fi
wait; rc=0
echo "stage-in:     $(python3 -I $H/cmp.py si.txt sn.txt > c.txt || echo WRONG) $(head -1 c.txt)"; grep -q ' 0 different' c.txt || { cut -c1-200 c.txt; rc=1; }
python3 -I $H/pics.py di.raw dn.raw pictures.png > p.txt && echo "tessellation: 6 pictures like Intel's" || { echo "tessellation: WRONG"; cat p.txt dn.txt | cut -c1-200; rc=1; }
[ -f pn.txt ] && { echo "Transport Fever 2: $(tail -1 pn.txt)"; grep REFUSED pn.txt | head -8; grep -q ' 0 refused' pn.txt || rc=1; }
exit $rc
