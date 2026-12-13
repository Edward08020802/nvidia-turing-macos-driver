#!/bin/bash
# Build build/nvgpud/nvgpud (the GPU service), build/nvc/libnvc.a (client library) and build/nvc/nvctest.
# Runs tools/nvgsp/build.sh first: it assembles kernels/*.s into build/nvgsp/kernels.h and builds msgq.o.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
R=$ROOT/ref/open-gpu-kernel-modules/src
"$ROOT/tools/nvgsp/build.sh" > /dev/null
OUT=$ROOT/build/nvgpud
NVC=$ROOT/build/nvc
mkdir -p "$OUT" "$NVC"
INC=(-I"$R/common/sdk/nvidia/inc" -I"$R/common/shared/msgq" -I"$R/common/shared/msgq/inc")
# nvgpud.c #includes tools/nvgsp/gsp_core.c (shared with nvgsp), hence -Wno-unused-function.
clang -O2 -Wall -Wextra -Wno-unused-parameter -Wno-unused-function "${INC[@]}" -c "$ROOT/tools/nvgpud/nvgpud.c" \
  -o "$OUT/nvgpud.o"
clang "$OUT/nvgpud.o" "$ROOT/build/nvgsp/msgq.o" -framework IOKit -framework CoreFoundation -o "$OUT/nvgpud"
clang -O2 -Wall -Wextra -c "$ROOT/tools/nvc/nvc.c" -o "$NVC/nvc.o"
rm -f "$NVC/libnvc.a"
ar rcs "$NVC/libnvc.a" "$NVC/nvc.o"
clang -O2 -Wall -Wextra -I"$ROOT/tools/nvc" -I"$ROOT/build/nvgsp" "$ROOT/tools/nvc/nvctest.c" "$NVC/libnvc.a" \
  -o "$NVC/nvctest"
echo "built $OUT/nvgpud $NVC/libnvc.a $NVC/nvctest"
