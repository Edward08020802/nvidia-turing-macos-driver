#!/bin/bash
# Build build/nvgsp/nvgsp (userspace GSP-RM boot tool; needs NVBoot.kext with its user client loaded).
# msgq.c is NVIDIA's own shared queue library from open-gpu-kernel-modules, compiled as-is.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
R=$ROOT/ref/open-gpu-kernel-modules/src
OUT=$ROOT/build/nvgsp
mkdir -p "$OUT"
INC=(-I"$R/common/sdk/nvidia/inc" -I"$R/common/shared/msgq" -I"$R/common/shared/msgq/inc")
# Compute kernels: kernels/*.s -> build/nvgsp/kernels.h (C arrays kKernel<Name>), assembled by tools/sass.py.
python3 -I "$ROOT/tools/sass.py" --selftest > /dev/null || { echo "sass.py selftest failed"; exit 1; }
: > "$OUT/kernels.h.tmp"
for k in exit store_tid store_tid_auto iota_sq gid smem_rev atomics saxpy; do
  name=kKernel$(echo "$k" | perl -pe 's/(^|_)(\w)/\U$2/g')
  (cd "$ROOT" && python3 -I tools/sass.py "kernels/$k.s" -c "$name") >> "$OUT/kernels.h.tmp"
done
mv "$OUT/kernels.h.tmp" "$OUT/kernels.h"
clang -O2 -Wall -Wextra -Wno-unused-parameter "${INC[@]}" -c "$R/common/shared/msgq/msgq.c" -o "$OUT/msgq.o"
# gsp_core.c is #included by nvgsp.c and nvgpud.c; each uses part of it, hence -Wno-unused-function.
clang -O2 -Wall -Wextra -Wno-unused-parameter -Wno-unused-function "${INC[@]}" -I"$OUT" -c "$ROOT/tools/nvgsp/nvgsp.c" -o "$OUT/nvgsp.o"
clang "$OUT/nvgsp.o" "$OUT/msgq.o" -framework IOKit -framework CoreFoundation -o "$OUT/nvgsp"
echo "built $OUT/nvgsp"
