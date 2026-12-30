#!/bin/bash
# build.sh: decision tests, then P15AudioPlug.kext -> build/nvaudioplug/. Installs nothing (install.sh does).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd); SRC=$ROOT/tools/nvaudioplug; OUT=$ROOT/build/nvaudioplug
SDK=$(xcrun --show-sdk-path); KH=$SDK/System/Library/Frameworks/Kernel.framework/Headers
CCKEXT=$(dirname "$(xcrun -f clang)")/../lib/clang/$(clang -dumpversion | cut -d. -f1)/lib/darwin/libclang_rt.cc_kext.a
FLAGS=(-arch x86_64 -mmacosx-version-min=26.5 -isysroot "$SDK" -nostdinc -I"$KH" -I"$KH/../PrivateHeaders"
       -mkernel -mno-implicit-float -DKERNEL -DKERNEL_PRIVATE=0 -DDRIVER_PRIVATE -DAPPLE -DNeXT -O2 -g
       -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations -Wno-inconsistent-missing-override -Wno-#warnings -fno-common)
mkdir -p "$OUT"; rm -rf "$OUT/obj" "$OUT/P15AudioPlug.kext"; mkdir -p "$OUT/obj" "$OUT/P15AudioPlug.kext/Contents/MacOS"
cc -Wall -Wextra -Werror -fsanitize=address,undefined "$SRC/test.c" -o "$OUT/test" && "$OUT/test"
clang -x c "${FLAGS[@]}" -std=c11 -c "$SRC/kmod_info.c" -o "$OUT/obj/kmod_info.o"
clang++ "${FLAGS[@]}" -std=c++17 -fapple-kext -fno-rtti -fno-exceptions -c "$SRC/P15AudioPlug.cpp" -o "$OUT/obj/P15AudioPlug.o"
clang++ -arch x86_64 -mmacosx-version-min=26.5 -isysroot "$SDK" -nostdlib -Xlinker -kext "$OUT/obj/kmod_info.o" "$OUT/obj/P15AudioPlug.o" \
  -L"$SDK/usr/lib" -lkmodc++ -lkmod "$CCKEXT" -o "$OUT/P15AudioPlug.kext/Contents/MacOS/P15AudioPlug"
cp "$SRC/Info.plist" "$OUT/P15AudioPlug.kext/Contents/Info.plist"; plutil -lint "$OUT/P15AudioPlug.kext/Contents/Info.plist" >/dev/null
codesign -s - --force "$OUT/P15AudioPlug.kext" 2>/dev/null
echo "built $OUT/P15AudioPlug.kext $(dwarfdump --uuid "$OUT/P15AudioPlug.kext/Contents/MacOS/P15AudioPlug" | awk '{print $2}')"
