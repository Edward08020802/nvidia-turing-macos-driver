#!/bin/bash
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SRC=$ROOT/tools/nvdpmst
OUT=$ROOT/build/nvdpmst
LILU=${LILU:-$HOME/IrisXeMetal/ext/lilu/Lilu}
KSDK=${KSDK:-$HOME/IrisXeMetal/build/audio/MacKernelSDK}
LILU_KEXT=${LILU_KEXT:-/Volumes/OPENCORE/EFI/OC/Kexts/Lilu.kext}
SDK=$(xcrun --show-sdk-path)
CCKEXT=$(dirname "$(xcrun -f clang)")/../lib/clang/$(clang -dumpversion | cut -d. -f1)/lib/darwin/libclang_rt.cc_kext.a
VER=1.0.0
FLAGS=(-arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -nostdinc -I"$LILU" -I"$KSDK/Headers"
       -mkernel -mno-implicit-float -fno-builtin -fno-common -fvisibility=hidden -fno-asynchronous-unwind-tables
       -DKERNEL -DKERNEL_PRIVATE=0 -DDRIVER_PRIVATE -DAPPLE -DNeXT -DAPPLE_KEXT_ASSERTIONS=1
       -DPRODUCT_NAME=P15NVDPMSTFix -DMODULE_VERSION=$VER -DLILU_CUSTOM_IOKIT_INIT=1
       -O2 -g -Wall -Wno-unused-parameter -Wno-deprecated-declarations -Wno-inconsistent-missing-override
       -Wno-unknown-warning-option -Wno-ossharedptr-misuse -Wno-vla -Wno-c++11-narrowing -Wno-macro-redefined)
CXX=(-std=c++17 -fapple-kext -fno-rtti -fno-exceptions)
rm -rf "$OUT"; mkdir -p "$OUT/obj" "$OUT/P15NVDPMSTFix.kext/Contents/MacOS"
clang -x c "${FLAGS[@]}" -std=c11 -c "$SRC/kmod_info.c" -o "$OUT/obj/kmod_info.o"
clang++ "${FLAGS[@]}" "${CXX[@]}" -c "$LILU/Library/plugin_start.cpp" -o "$OUT/obj/plugin_start.o"
clang++ "${FLAGS[@]}" "${CXX[@]}" -c "$SRC/P15NVDPMSTFix.cpp" -o "$OUT/obj/P15NVDPMSTFix.o"
clang++ -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -nostdlib -Xlinker -kext -static \
  "$OUT/obj/kmod_info.o" "$OUT/obj/plugin_start.o" "$OUT/obj/P15NVDPMSTFix.o" \
  -L"$KSDK/Library/x86_64" -lkmod -L"$SDK/usr/lib" -lkmodc++ "$CCKEXT" \
  -o "$OUT/P15NVDPMSTFix.kext/Contents/MacOS/P15NVDPMSTFix"
cp "$SRC/Info.plist" "$OUT/P15NVDPMSTFix.kext/Contents/Info.plist"
plutil -lint "$OUT/P15NVDPMSTFix.kext/Contents/Info.plist"
echo "built $OUT/P15NVDPMSTFix.kext"
