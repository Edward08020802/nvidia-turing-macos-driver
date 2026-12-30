#!/bin/bash
# Build libgpuprefer.dylib, install it to /usr/local/lib, and (with --steam) put every installed Steam game on the
# NVIDIA GPU through its launch options (Steam must be closed for that step). See gpuprefer.m and steam-gpu.py.
#   tools/gpuprefer/install.sh            build + install the library and the launcher only
#   tools/gpuprefer/install.sh --steam    also run steam-gpu.py --apply (all installed games)
#   tools/gpuprefer/install.sh --undo     put back the library that the last install replaced
#   tools/gpuprefer/install.sh --remove   steam-gpu.py --remove, then delete the library
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
B=$HERE/../../build/gpuprefer
LIB=/usr/local/lib/libgpuprefer.dylib
PREV=/Library/NullMoth/backup-gpuprefer/libgpuprefer.dylib   # the library the last install replaced
mode=${1:-}
sum() { shasum -a 256 "$1" | cut -c1-12; }

if [ "$mode" = --undo ]; then
  [ -f "$PREV" ] || { echo "nothing to undo: no $PREV"; exit 2; }
  codesign --verify --strict "$PREV"
  sudo install -S -m 755 "$PREV" "$LIB" && echo "put back $LIB ($(sum "$LIB")); games started from now on use it"
  exit 0
fi

if [ "$mode" = --remove ]; then
  python3 -I "$HERE/steam-gpu.py" --remove
  sudo rm -f "$LIB" /usr/local/bin/gpuprefer-run && echo "removed $LIB and /usr/local/bin/gpuprefer-run"
  exit 0
fi

mkdir -p "$B"
D=(); [ -f "$HERE/../../build/nvplugin/built" ] && D=(-DGLK_LOCAL_BUILD="\"$(cut -d' ' -f1 "$HERE/../../build/nvplugin/built")\"")   # tools/nvplugin's build
clang ${D[@]+"${D[@]}"} -dynamiclib -arch x86_64 -O2 -Wall -Wno-deprecated-declarations \
  -framework AppKit -framework Metal -framework OpenGL -framework QuartzCore -framework Foundation \
  -install_name "$LIB" "$HERE/gpuprefer.m" -o "$B/libgpuprefer.dylib"
codesign --force --sign - "$B/libgpuprefer.dylib"
sudo mkdir -p /usr/local/lib
if [ -f "$LIB" ] && [ "$(sum "$LIB")" != "$(sum "$B/libgpuprefer.dylib")" ]; then
  sudo mkdir -p "$(dirname "$PREV")"; sudo cp -p "$LIB" "$PREV"; echo "previous library ($(sum "$PREV")) kept in $PREV (install.sh --undo)"
fi
sudo install -S -m 755 "$B/libgpuprefer.dylib" "$LIB"   # -S: a new file + rename, so a running game keeps its own copy
sudo mkdir -p /usr/local/bin
sudo install -m 755 "$HERE/gpuprefer-run" /usr/local/bin/gpuprefer-run
echo "installed $LIB ($(shasum -a 256 "$LIB" | cut -c1-12)) and /usr/local/bin/gpuprefer-run"

if [ "$mode" = --steam ]; then
  python3 -I "$HERE/steam-gpu.py" --apply
fi
