#!/bin/bash
# One-time setup for tools/winenvk/wine-nvk: prefix ~/.wine-nvk + DXVK dlls. Wine = Gcenx wine-devel 11.21 in
# /Applications/Wine Devel.app; DXVK 3.1.1 unpacked in ~/Downloads/wine-dxvk (both sha256-checked against GitHub).
set -e
HERE=$(cd "$(dirname "$0")" && pwd); D=${1:-$HOME/Downloads/wine-dxvk/dxvk-3.1.1}
"$HERE/wine-nvk" wineboot -i
P=${WINEPREFIX:-$HOME/.wine-nvk}/drive_c/windows
for f in d3d10core d3d11 dxgi d3d9 d3d8; do cp "$D/x64/$f.dll" "$P/system32/"; cp "$D/x32/$f.dll" "$P/syswow64/"; done
"$HERE/wine-nvk" regedit /S "$("$HERE/wine-nvk" winepath -w "$HERE/dxvk.reg")"   # DXVK for games; Steam's browser keeps Wine's own d3d11 (DXVK there = black Steam window)
echo "DXVK installed into $P"
