#!/bin/bash
# gapcmp.sh [bundle | installed]: passgap.m on the T2000 against the Intel GPU; the bundle is loaded into the test process only.
ROOT=$(cd "$(dirname "$0")/../.." && pwd); B=${1:-$ROOT/build/nvplugin/NVMTLDriver.bundle}; O=$ROOT/build/nvplugin/test; mkdir -p "$O"; cd "$O" || exit 2
clang -fobjc-arc -O1 -w "$ROOT/tools/nvpass/passgap.m" -framework Metal -framework Foundation -framework IOKit -o passgap || exit 2
run() { local g=$1 i=0 n=29; : > gap-$g.txt; while [ $i -lt $n ]; do ./passgap $g $i $n >> gap-$g.txt 2>/dev/null; tail -1 gap-$g.txt | grep -q DONE && break   # an abort ends the process: go on after it
  echo " CRASH" >> gap-$g.txt; i=$(( $(grep -oE '^ ?[0-9]+ ' gap-$g.txt | tail -1) + 1 )); done; }
R=$ROOT/build/nvplugin/ref-gap-$(shasum "$ROOT/tools/nvpass/passgap.m" | cut -c1-12)-$(sw_vers -buildVersion).txt   # the Intel results, kept
rm -f gap.log; if [ -f "$R" ]; then cp "$R" gap-intel.txt; else run intel; cp gap-intel.txt "$R"; fi
( [ "$B" = installed ] || export TEXBUNDLE=$B; export NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH=$O/gap.log NVMTL_NO_FAILED_AIR=1; run nvidia )
python3 -I - <<'P'
import re, sys
def load(g): return {int(m[1]): (m[2].strip(), m[3].strip()) for l in open(f'gap-{g}.txt') if (m := re.match(r'\s*(\d+) (.{46})(.*)', l))}
def like(a, b):   # one step of rounding in an 8-bit channel is allowed (Intel stores .5 as 80, the T2000 as 7f)
    x, y = a.split(), b.split()
    return len(x) == len(y) and all(p == q or (len(p) == len(q) == 8 and re.fullmatch('[0-9a-f]{16}', p + q) and all(abs(int(p[k:k+2], 16) - int(q[k:k+2], 16)) < 2 for k in (0, 2, 4, 6))) for p, q in zip(x, y))
i, n = load('intel'), load('nvidia'); bad = [k for k in i if not like(n.get(k, ('', 'MISSING'))[1], i[k][1])]
for k in bad: print(f'{k:2} {i[k][0]}\n   Intel {i[k][1]}\n   T2000 {n.get(k, ("", "MISSING"))[1]}')
print(f'passes: {len(i) - len(bad)} of {len(i)} like Intel'); sys.exit(bool(bad))
P
