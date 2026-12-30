#!/bin/bash
# build.sh [plugin | translator | all] [--installed-translator]: nullmoth 3.2's Metal plugin and its shader translator with every fix of
# this project, from nullmoth's published source (ref/nullmoth-v3.2, tag v3.2) and the patches listed in plugin.series and translator.series.
#   -> build/nvplugin/NVMTLDriver.bundle (a copy of the installed bundle with the two new files, sealed) and build/nvplugin/libgpuprefer.dylib
# Installs nothing: test.sh checks the build, install.sh puts it in. The translator needs Rust (https://rustup.rs) and takes a few minutes the first time.
# --installed-translator: keep the installed translator (when only the plugin changed and the installed one is this series).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd); H=$ROOT/tools/nvplugin; OUT=$ROOT/build/nvplugin; NM=$ROOT/ref/nullmoth-v3.2; VKH=$ROOT/ref/Vulkan-Headers
INSTALLED=/Library/GPUBundles/NVMTLDriver.bundle; D=$OUT/libnvmtl_translate.dylib
what=all; keep=0; for a in "$@"; do case "$a" in plugin|translator|all) what=$a;; --installed-translator) keep=1;; *) echo "usage: $0 [plugin | translator | all] [--installed-translator]"; exit 2;; esac; done
[ "$(git -C "$NM" describe --tags 2>/dev/null)" = v3.2 ] || { echo "STOP: $NM is not nullmoth at tag v3.2 (SOURCES.md)"; exit 1; }
[ -z "$(git -C "$NM" status --porcelain plugin translator)" ] || { echo "STOP: $NM has local changes"; exit 1; }
[ "$(git -C "$VKH" describe --tags 2>/dev/null)" = v1.4.362 ] || { echo "STOP: $VKH is not at v1.4.362"; exit 1; }
[ -d "$INSTALLED" ] || { echo "STOP: nullmoth 3.2 is not installed ($INSTALLED)"; exit 1; }
mkdir -p "$OUT"; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
series() { sed 's/#.*//' "$H/$1" | awk 'NF{print $1}'; }
patched() { cp -R "$NM/$1" "$T/$1"; local p; for p in $(series "$1.series"); do patch -s -p1 --fuzz=0 --no-backup-if-mismatch -d "$T/$1" < "$ROOT/tools/$p" || { echo "STOP: $p does not apply"; exit 1; }; done; }
if [ $keep = 1 ]; then cp "$INSTALLED/Contents/MacOS/libnvmtl_translate.dylib" "$D"
elif [ $what != plugin ]; then
  export PATH=$HOME/.cargo/bin:$PATH; command -v cargo >/dev/null || { echo "STOP: cargo not found (Rust: https://rustup.rs)"; exit 1; }
  patched translator; S=$OUT/translator-src; mkdir -p "$S"
  rsync -a --checksum --delete --exclude target --exclude Cargo.lock "$T/translator/" "$S/"   # unchanged files keep their time: cargo rebuilds only what changed
  export RUSTFLAGS="--remap-path-prefix=$S=/src --remap-path-prefix=$HOME/.cargo=/cargo --remap-path-prefix=$HOME=/build" CARGO_INCREMENTAL=0
  cargo build --release --manifest-path "$S/wrapper/Cargo.toml" --target-dir "$OUT/target" > "$OUT/cargo.log" 2>&1 || { grep -A12 '^error' "$OUT/cargo.log" | head -60; exit 4; }
  cp "$OUT/target/release/libnvmtl_translate.dylib" "$D"; strip -S "$D"; install_name_tool -id @rpath/libnvmtl_translate.dylib "$D"; codesign -f -s - "$D" 2>/dev/null
fi
[ $what = translator ] && { echo "translator $(shasum -a 256 "$D" | cut -c1-16)"; exit 0; }
[ -f "$D" ] || { echo "STOP: no translator built yet (build.sh all)"; exit 1; }
patched plugin
# libgpuprefer calls these two by name; it may do so only while they look like this
for f in 'static NSData \*nvmtl_gl_lower(NSData \*[^,]*, NSData \*[^,]*, NSData \*\*[^,]*, NSString \*\*' 'nvmtl_gl_make_function(NSData \*[^,]*, NSString \*[^,]*, NSString \*[^,]*, NSData \*[^,]*, NSError \*\*'; do
  cat "$T"/plugin/*.m | tr '\n' ' ' | tr -s ' ' | grep -q "$f" || { echo "STOP: nvmtl_gl_lower / nvmtl_gl_make_function changed; check tools/gpuprefer/gpuprefer.m"; exit 1; }; done
B=$T/NVMTLDriver.bundle; cp -R "$INSTALLED" "$B"
( cd "$T/plugin" && xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -bundle -fobjc-arc -O1 -DNVMTL_RELEASE=1 \
    -Wno-protocol -Wno-incomplete-implementation -Werror -I"$VKH/include" -o "$B/Contents/MacOS/NVMTLDriver" \
    NVMTLDevice.m nvmtl_dlss.c dlss/elfhost.c dlss/lnxlibc.c -framework Foundation -framework Metal -framework IOSurface \
    -framework IOKit -framework CoreFoundation -framework MetalFX -liconv )
cp "$D" "$B/Contents/MacOS/libnvmtl_translate.dylib"; codesign -f -s - "$B" 2>/dev/null; codesign --verify --strict "$B"
rm -rf "$OUT/NVMTLDriver.bundle" "$OUT/tested"; ditto "$B" "$OUT/NVMTLDriver.bundle"
U=$(otool -l "$OUT/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" | awk '/uuid/{print $2; exit}'); X=$(shasum -a 256 "$OUT/NVMTLDriver.bundle/Contents/MacOS/libnvmtl_translate.dylib" | cut -c1-16)
echo "$U $X" > "$OUT/built"
clang -dynamiclib -arch x86_64 -O2 -Wall -Wno-deprecated-declarations -DGLK_LOCAL_BUILD="\"$U\"" -framework AppKit -framework Metal -framework OpenGL -framework QuartzCore \
  -framework Foundation -install_name /usr/local/lib/libgpuprefer.dylib "$ROOT/tools/gpuprefer/gpuprefer.m" -o "$OUT/libgpuprefer.dylib"
codesign -f -s - "$OUT/libgpuprefer.dylib" 2>/dev/null
echo "plugin $U  translator $X  -> $OUT/NVMTLDriver.bundle"
