#!/bin/bash
# build32.sh <rev> <out>: build the translator at <rev> of the src32 worktree like nullmoth's build_xlate_release.sh
set -euo pipefail
REV=$1; OUT=$2; X=$HOME/NvidiaTuringDriver/build/xlate
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
git -C $X/src32 archive "$REV" | tar x -C "$T"
export PATH=$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin
export RUSTFLAGS="--remap-path-prefix=$T=/src --remap-path-prefix=$HOME/.cargo=/cargo --remap-path-prefix=$HOME=/build"
mkdir -p "$OUT"
( cd "$T" && cargo build --release --manifest-path wrapper/Cargo.toml --target-dir "$X/target32" ) > "$OUT/cargo.log" 2>&1 || { grep -A8 '^error' "$OUT/cargo.log" | head -40; exit 4; }
D=$OUT/libnvmtl_translate.dylib; cp $X/target32/release/libnvmtl_translate.dylib $D
strip -S $D; install_name_tool -id @rpath/libnvmtl_translate.dylib $D; codesign -f -s - $D
echo "$REV $(git -C $X/src32 rev-parse --short $REV) sha $(shasum -a 256 $D | cut -c1-8) warnings $(grep -c '^warning' $OUT/cargo.log || true)"
