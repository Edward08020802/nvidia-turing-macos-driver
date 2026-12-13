#!/bin/bash
# build32-pub.sh [--ext]: build the nullmoth 3.2 translator with this project's fixes from the published sources:
# nullmoth's v3.2 translator (ref/nullmoth-v3.2/translator, tag v3.2) + patches/translator-3.2-port.patch (and, with
# --ext, patches/translator-3.2-port-ext.patch on top), the way build32.sh / nullmoth's build_xlate_release.sh do:
#   -> build/xlate/rel32-port/libnvmtl_translate.dylib      (--ext: build/xlate/rel32-port-ext/)
# stripped, install name @rpath/libnvmtl_translate.dylib, ad-hoc signed. Needs Rust (cargo; https://rustup.rs).
# Install: tools/xlate/install32.sh <that dylib>  (or ./install.sh install translator).
# License: the translator and the patches are LGPL-3.0-or-later (tools/xlate/LICENSE.md); this script is MIT.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NM=$ROOT/ref/nullmoth-v3.2
P=$ROOT/tools/xlate/patches
ext=0; [ "${1:-}" = --ext ] && ext=1
OUT=$ROOT/build/xlate/rel32-port; [ $ext = 1 ] && OUT=$ROOT/build/xlate/rel32-port-ext
[ "$(git -C "$NM" describe --tags 2>/dev/null)" = v3.2 ] || { echo "STOP: $NM is not nullmoth at tag v3.2 (see SOURCES.md)"; exit 1; }
export PATH=$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin
command -v cargo >/dev/null || { echo "STOP: cargo not found (install Rust: https://rustup.rs)"; exit 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cp -R "$NM/translator/." "$T/"
( cd "$T" && git apply "$P/translator-3.2-port.patch" && { [ $ext = 0 ] || git apply "$P/translator-3.2-port-ext.patch"; } ) \
  || { echo "STOP: the patches do not apply to $NM/translator"; exit 1; }
export RUSTFLAGS="--remap-path-prefix=$T=/src --remap-path-prefix=$HOME/.cargo=/cargo --remap-path-prefix=$HOME=/build"
mkdir -p "$OUT"
( cd "$T" && cargo build --release --manifest-path wrapper/Cargo.toml --target-dir "$ROOT/build/xlate/target32" ) \
  > "$OUT/cargo.log" 2>&1 || { grep -A8 '^error' "$OUT/cargo.log" | head -40; exit 4; }
D=$OUT/libnvmtl_translate.dylib
cp "$ROOT/build/xlate/target32/release/libnvmtl_translate.dylib" "$D"
strip -S "$D"; install_name_tool -id @rpath/libnvmtl_translate.dylib "$D"; codesign -f -s - "$D"
echo "built $D: sha256 $(shasum -a 256 "$D" | cut -c1-8), warnings $(grep -c '^warning' "$OUT/cargo.log" || true)"
