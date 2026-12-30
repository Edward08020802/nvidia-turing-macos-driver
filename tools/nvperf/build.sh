#!/bin/bash
# build.sh: builds build/nvperf/nvperf and build/nvperf/gpuclock (x86_64) against nullmoth's RM transport (nvRmApi.c, nvrm_xnu.c), taken from
# the NVK patch chain in ref/nullmoth-nvidia-macos-driver/nvk (v2.9), and the 620.70.06 open-gpu-kernel-modules headers
# (the RM inside the installed NVRM.kext is 620.70.06). The 620 nv.h has one kernel-only inline outside its NVRM guard;
# an overlay copy wraps it so user space compiles.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NM=$ROOT/ref/nullmoth-nvidia-macos-driver; NVK=$NM/nvk; O=$ROOT/ref/open-gpu-kernel-modules-620.70.06
OUT=$ROOT/build/nvperf; T=$OUT/mesa; N=$T/src/nouveau/vulkan/nvkmd/nvrm
for d in src/nvidia/arch/nvalloc/common/inc src/nvidia/arch/nvalloc/unix/include src/common/sdk/nvidia/inc src/nvidia/inc/kernel; do
  [ -d "$O/$d" ] || { echo "STOP: $O/$d missing (sparse checkout: git -C $O sparse-checkout add $d)"; exit 2; }
done
rm -rf "$T" "$OUT/ovl"; mkdir -p "$T" "$OUT/ovl"
for p in nvk-macos nvk-fixes-after-def16 nvk-620-kernel nvk-recycle nvk-slab nvk-slabdef nvk-hubfix nvk-perf-boost-burst \
         nvk-rated-tdp nvk-gps-maxpower nvk-metal-wsi nvk-card-select nvk-warnings nvk-unbound-stage nvk-diag-nofollow; do
  (cd "$T" && git apply --unsafe-paths --include='src/nouveau/vulkan/nvkmd/nvrm/nvRmApi*' \
     --include='src/nouveau/vulkan/nvkmd/nvrm/nvrm_xnu*' --include='*/nvrm_surfshare_abi.h' --include='*/nv-haiku.h' \
     --include='*/nvmtl_cfg.h' "$NVK/$p.patch")
done
cp "$O/src/nvidia/arch/nvalloc/unix/include/nv.h" "$OUT/ovl/nv.h"
python3 -I - "$OUT/ovl/nv.h" <<'EOF'
import sys
p = sys.argv[1]; s = open(p).read()
a = s.index("static inline NvBool nv_verify_nvfp_control_or_put")
b = s.index("\n}\n", a) + 3
open(p, "w").write(s[:a] + "#ifdef NVRM\n" + s[a:b] + "#endif\n" + s[b:])
EOF
for tool in nvperf gpuclock; do
xcrun clang -arch x86_64 -mmacosx-version-min=14.0 -O1 -w -o "$OUT/$tool" "$(dirname "$0")/$tool.c" "$N/nvRmApi.c" "$N/nvrm_xnu.c" \
  -I"$OUT/ovl" -I"$N" -I"$O/src/nvidia/arch/nvalloc/common/inc" -I"$O/src/nvidia/arch/nvalloc/unix/include" \
  -I"$O/src/common/sdk/nvidia/inc" -I"$O/src/nvidia/inc/kernel" -framework IOKit -framework CoreFoundation
echo "built $OUT/$tool"
done
