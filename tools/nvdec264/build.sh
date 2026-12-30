#!/bin/sh
# build.sh: makes build/nvdec264/libnvdec_h264_t2d_fast.dylib from the INSTALLED libnvdec_h264_t2d.dylib (read only)
# and tools/nvdec264/fastpath.c, signs it ad hoc and builds the test tools. Installs nothing (install.sh does that).
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
T=$ROOT/tools/nvdec264
O=$ROOT/build/nvdec264
SRC=/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvdec_h264_t2d.dylib
[ -f "$O/libnvdec_h264_t2d.orig.dylib" ] || cp "$SRC" "$O/libnvdec_h264_t2d.orig.dylib"   # the input, kept for A/B tests
mkdir -p "$O"
clang -c -Os -arch x86_64 -mmacosx-version-min=12.0 -fno-stack-protector -fno-asynchronous-unwind-tables \
  -fno-exceptions -fno-omit-frame-pointer -fno-builtin -ffreestanding -o "$O/fastpath.o" "$T/fastpath.c"
clang -c -arch x86_64 -o "$O/waitloop.o" "$T/waitloop.s"
clang -c -arch x86_64 -o "$O/emitpatch.o" "$T/emitpatch.s"
python3 -I "$T/make_t2d_fast.py" "$O/libnvdec_h264_t2d.orig.dylib" "$O" "$O/libnvdec_h264_t2d_fast.dylib"
codesign -f -s - "$O/libnvdec_h264_t2d_fast.dylib"
codesign --verify "$O/libnvdec_h264_t2d_fast.dylib" && echo "signed: $O/libnvdec_h264_t2d_fast.dylib"
shasum -a 256 "$O/libnvdec_h264_t2d_fast.dylib"
# test tools: the VideoToolbox harness and the Relaydesk insert library
clang -O2 -fobjc-arc -arch x86_64 -o "$O/vtharness" "$T/vtharness.m" \
  -framework Foundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation -framework CoreImage -framework ImageIO -framework CoreGraphics
clang -O2 -arch x86_64 -dynamiclib -o "$O/libvtinject.dylib" "$T/vtinject.c" \
  -framework VideoToolbox -framework CoreMedia -framework CoreFoundation
codesign -f -s - "$O/vtharness" "$O/libvtinject.dylib"
echo "built $O/vtharness $O/libvtinject.dylib"
