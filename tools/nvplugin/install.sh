#!/bin/bash
# install.sh | --undo | --status : the driver build of build.sh (plugin, translator and libgpuprefer together) into nullmoth 3.2's installed bundle.
# Replaces nullmoth's own 3.2 files or an earlier build of this project, nothing else. What was there goes to /Library/NullMoth/nvplugin/<id>, and
# --undo puts it back, one install at a time. Only a build that test.sh passed goes in (--untested skips that).
# Runs from a test starter (boot-arg nvtest=1) unless NV_ANY_BOOT=1. Programs started afterwards use it; WindowServer (the desktop) from the next restart.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd); O=$ROOT/build/nvplugin; N=$O/NVMTLDriver.bundle/Contents/MacOS
B=/Library/GPUBundles/NVMTLDriver.bundle; M=$B/Contents/MacOS; CR=$B/Contents/_CodeSignature/CodeResources; GP=/usr/local/lib/libgpuprefer.dylib
XSUM=/Library/NullMoth/backup-xlate-stock-3.2/installed.sha256; SD=/Library/NullMoth/nvplugin
uuid() { otool -l "$1" | awk '/uuid/{print $2; exit}'; }
sha() { shasum -a 256 "$1" | cut -c1-64; }
id() { echo "$(uuid "$1/NVMTLDriver") $(sha "$1/libnvmtl_translate.dylib" | cut -c1-16)"; }
status() { echo "installed: $(id "$M")$( [ -f "$O/built" ] && [ "$(id "$M")" = "$(cat "$O/built")" ] && echo ' (the build in build/nvplugin)'), seal $(codesign --verify --strict "$B" 2>/dev/null && echo verifies || echo 'DOES NOT verify')"
  [ -s "$SD/history" ] && echo "undo goes back to: $(tail -1 "$SD/history")" || echo "undo: nothing to go back to"; }
mode=install; untested=0
for a in "$@"; do case "$a" in --status) status; exit 0;; --undo) mode=undo;; --untested) untested=1;; *) echo "usage: $0 [--untested] | --undo | --status"; exit 2;; esac; done
codesign --verify --strict "$B" || { echo "STOP: the installed bundle's seal does not verify"; exit 2; }
if [ $mode = undo ]; then
  [ -s "$SD/history" ] || { echo "nothing to undo"; exit 2; }
  SRC=$SD/$(tail -1 "$SD/history" | tr ' ' '-'); [ "$(id "$SRC")" = "$(tail -1 "$SD/history")" ] || { echo "STOP: the copy in $SRC is damaged"; exit 2; }; H=$SRC/libgpuprefer.dylib
else
  SRC=$N; H=$O/libgpuprefer.dylib; [ -f "$O/built" ] && [ "$(id "$SRC")" = "$(cat "$O/built")" ] || { echo "STOP: no build (tools/nvplugin/build.sh)"; exit 2; }
  [ "$(id "$M")" = "$(id "$SRC")" ] && { echo "already installed"; status; exit 0; }
  [ $untested = 1 ] || cmp -s "$O/built" "$O/tested" || { echo "STOP: test.sh has not passed on this build (--untested installs it anyway)"; exit 2; }
  [ "${NV_ANY_BOOT:-0}" = 1 ] || case " $(sysctl -n kern.bootargs) " in *" nvtest=1 "*) ;; *) echo "STOP: not a test starter boot (NV_ANY_BOOT=1 installs anyway)"; exit 2;; esac
  cur=$(uuid "$M/NVMTLDriver")   # nullmoth 3.2 and the builds of this project are listed in gpuprefer.m
  grep -q "\"3\.2[^\"]*\", \"$cur\"" "$ROOT/tools/gpuprefer/gpuprefer.m" || grep -q "^$cur " "$SD/ours" 2>/dev/null || { echo "STOP: the installed plugin $cur is not nullmoth 3.2 or a build of this project"; exit 2; }
fi
missing=$(comm -23 <(nm -gU "$M/libnvmtl_translate.dylib" | awk '{print $3}' | sort) <(nm -gU "$SRC/libnvmtl_translate.dylib" | awk '{print $3}' | sort))
[ -z "$missing" ] || [ $mode = undo ] || { echo "STOP: the translator lacks export(s) $missing"; exit 2; }
sudo -n true 2>/dev/null || sudo -v   # sudo -v alone asks for a password even where commands need none
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir "$T/was" "$T/new"; cp "$M/NVMTLDriver" "$M/libnvmtl_translate.dylib" "$CR" "$T/was/"
if [ $mode = install ]; then
  I=$(id "$M"); K=$SD/${I/ /-}
  if [ ! -d "$K" ]; then sudo mkdir -p "$K.part"; sudo cp -p "$M/NVMTLDriver" "$M/libnvmtl_translate.dylib" "$K.part/"
    [ ! -f "$GP" ] || sudo cp -p "$GP" "$K.part/"; [ ! -f "$XSUM" ] || sudo cp -p "$XSUM" "$K.part/xlate-installed.sha256"; [ "$(id "$K.part")" = "$I" ]; sudo mv "$K.part" "$K"; fi
  echo "kept: $K"
fi
cp -R "$B" "$T/n.bundle"; cp "$SRC/NVMTLDriver" "$SRC/libnvmtl_translate.dylib" "$T/n.bundle/Contents/MacOS/"   # sealed as a copy: the live bundle only gets finished files
codesign -f -s - "$T/n.bundle" 2>/dev/null; codesign --verify --strict "$T/n.bundle"
cp "$T/n.bundle/Contents/MacOS/NVMTLDriver" "$T/n.bundle/Contents/MacOS/libnvmtl_translate.dylib" "$T/n.bundle/Contents/_CodeSignature/CodeResources" "$T/new/"
put() { sudo install -S -o root -g wheel -m 755 "$1/libnvmtl_translate.dylib" "$M/libnvmtl_translate.dylib" && sudo install -S -o root -g wheel -m 644 "$1/CodeResources" "$CR" &&
  sudo install -S -o root -g wheel -m 755 "$1/NVMTLDriver" "$M/NVMTLDriver" && codesign --verify --strict "$B"; }
if ! put "$T/new"; then put "$T/was" && echo "install FAILED, the previous files are back"; status; exit 1; fi
if [ $mode = install ]; then echo "$I" | sudo tee -a "$SD/history" >/dev/null; id "$M" | sudo tee -a "$SD/ours" >/dev/null
else sudo sed -i '' '$d' "$SD/history"; fi
if [ $mode = undo ] && [ ! -f "$SRC/xlate-installed.sha256" ]; then sudo rm -f "$XSUM"; else sudo mkdir -p "$(dirname "$XSUM")"; sha "$M/libnvmtl_translate.dylib" | sudo tee "$XSUM" >/dev/null; fi
if [ -f "$GP" ] && [ -f "$H" ]; then codesign --verify --strict "$H" && sudo install -S -o root -g wheel -m 755 "$H" "$GP" && echo "libgpuprefer: $(sha "$GP" | cut -c1-12)"; fi
sync; status
echo "Programs started from now on use it; WindowServer after the next restart. The first start translates the shaders again (slow once)."
