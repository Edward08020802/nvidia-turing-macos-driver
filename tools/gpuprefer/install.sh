#!/bin/bash
# Build libgpuprefer.dylib, install it to /usr/local/lib, and (with --steam) put every installed Steam game on the
# NVIDIA GPU through its launch options (Steam must be closed for that step). See gpuprefer.m and steam-gpu.py.
#   tools/gpuprefer/install.sh            build + install the library and the launcher only
#   tools/gpuprefer/install.sh --steam    also run steam-gpu.py --apply (all installed games)
#   tools/gpuprefer/install.sh --remove   steam-gpu.py --remove, then delete the library
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
B=$HERE/../../build/gpuprefer
LIB=/usr/local/lib/libgpuprefer.dylib
mode=${1:-}

if [ "$mode" = --remove ]; then
  python3 -I "$HERE/steam-gpu.py" --remove
  sudo rm -f "$LIB" /usr/local/bin/gpuprefer-run && echo "removed $LIB and /usr/local/bin/gpuprefer-run"
  exit 0
fi

mkdir -p "$B"
clang -dynamiclib -arch x86_64 -O2 -Wall -Wno-deprecated-declarations \
  -framework AppKit -framework Metal -framework OpenGL -framework Foundation \
  -install_name "$LIB" "$HERE/gpuprefer.m" -o "$B/libgpuprefer.dylib"
codesign --force --sign - "$B/libgpuprefer.dylib"
sudo mkdir -p /usr/local/lib
sudo install -m 755 "$B/libgpuprefer.dylib" "$LIB"
sudo mkdir -p /usr/local/bin
sudo install -m 755 "$HERE/gpuprefer-run" /usr/local/bin/gpuprefer-run
echo "installed $LIB ($(shasum -a 256 "$LIB" | cut -c1-12)) and /usr/local/bin/gpuprefer-run"

if [ "$mode" = --steam ]; then
  python3 -I "$HERE/steam-gpu.py" --apply
fi
