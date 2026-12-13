#!/bin/bash
# nvrtd3 on nullmoth 3.2: runtime power-off of the Quadro T2000 (tools/nvrtd3/build32.sh, HANDOFF 2026-12-06) <-> what is
# installed now (3.2 kexts + the tools/nvmtl32 plugin).
#   install32.sh            put build/nvrtd3-32/{NVRM.kext,NVAccel.kext} into /Library/Extensions and the patched plugin
#                           binary (+ bundle seal) into /Library/GPUBundles/NVMTLDriver.bundle, rebuild the auxiliary kernel
#                           collection, add the new plugin UUID to libgpuprefer, and set the TEST starter's boot-args
#                           (+nvrtd3=1 +nvrtd3pg=0 -nvfbhotplugpoll=5). TEST STARTER ONLY (kern.bootargs nvtest=1).
#                           The kexts take effect at the next restart; apps started after the install get the new plugin
#                           (it behaves as before without nvrtd3=1 on the boot line).
#   install32.sh --undo     put back what was installed before (newest backup in build/nvrtd3-32-backups), rebuild the
#                           collection, take the boot-args back out of the test config. Works from any boot.
#   install32.sh --status   what is on disk / loaded, and the debug.nvrtd3_* state
#   install32.sh --update   a newer build over an installed one (test starter); previous nvrtd3 kexts -> build/nvrtd3-32-prev
# Everything new runs only with nvrtd3=1 on the boot line: the everyday boot (EFI/OC, no nvrtd3=1) loads the same files
# and behaves as before. Not touched: EFI/OC, the system volume, NVRAM, SIP, NVRMFB (stays our MST/double-buffer build),
# the plugin bundle's other files (our translator).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=$ROOT/build/nvrtd3-32
EXT=/Library/Extensions
GB=/Library/GPUBundles/NVMTLDriver.bundle
GX=$GB/Contents/MacOS/NVMTLDriver
GCR=$GB/Contents/_CodeSignature/CodeResources
GP=/usr/local/lib/libgpuprefer.dylib
KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
K=/System/Library/Kernels/kernel
KB=/System/Library/KernelCollections/BootKernelExtensions.kc
KS=/System/Library/KernelCollections/SystemKernelExtensions.kc
BKROOT=$ROOT/build/nvrtd3-32-backups
OC=$ROOT/tools/nvtest/nvtest-oc.sh
STOCK_NVRM=191abe20afcec8b7a5b2fc9109583dd3; STOCK_ACCEL=312cd5700b9d41bef53d808ed785d8f0
PLUGIN_BEFORE_UUID=63E96304-B413-3237-A3DA-0EDEF56F4279   # 3.2 + tools/nvmtl32 (installed 2026-12-05 21:50)
fail() { echo "STOP: $*"; exit 1; }
md5k() { md5 -q "$1/Contents/MacOS/$2" 2>/dev/null || echo none; }
uuid() { otool -l "$1" 2>/dev/null | awk '/uuid/{print $2; exit}'; }
knows() { [ "$(strings -a "$1" 2>/dev/null | grep -c "$2" || true)" -ge 1 ]; }
ids() { kmutil inspect -a x86_64 -A "$1" 2>/dev/null | grep -oE '^[A-Za-z0-9_.-]+\.[A-Za-z0-9_.-]+' | sort -u; }
starter() { if sysctl -n kern.bootargs | tr ' ' '\n' | grep -qx nvtest=1; then echo TEST; else echo EVERYDAY; fi; }
what() { case "$1" in "$2") echo "stock 3.2 ($1)";; "$3") echo "nvrtd3 build ($1)";; *) echo "other ($1)";; esac; }

status() {
  echo "NVRM on disk:    $(what "$(md5k "$EXT/NVRM.kext" NVRM)" $STOCK_NVRM "$(md5k "$B/NVRM.kext" NVRM)")"
  echo "NVAccel on disk: $(what "$(md5k "$EXT/NVAccel.kext" NVAccel)" $STOCK_ACCEL "$(md5k "$B/NVAccel.kext" NVAccel)")"
  local u; u=$(uuid "$GX")
  case "$u" in $PLUGIN_BEFORE_UUID) echo "plugin on disk:  3.2 + Messages fix, no lazy device ($u)";;
    "$(uuid "$B/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver")") echo "plugin on disk:  nvrtd3 build, lazy device ($u)";;
    *) echo "plugin on disk:  other ($u)";; esac
  [ -f "$GP" ] && { knows "$GP" "$u" && echo "libgpuprefer:    knows this plugin (GL kernel bridge on)" || echo "libgpuprefer:    does NOT know this plugin (GL kernel bridge off)"; }
  echo "loaded NVRM:     UUID $(kextstat -l -b com.nullmoth.NVRM 2>/dev/null | awk "{print \$8}" | head -1), on disk $(uuid "$EXT/NVRM.kext/Contents/MacOS/NVRM")"
  echo "collection:      $(stat -f '%Sm %z B' "$KC" 2>/dev/null || echo missing)"
  echo "this boot:       $(starter) starter, boot-args: $(sysctl -n kern.bootargs | tr ' ' '\n' | grep -E '^nvrtd3' | tr '\n' ' ' || true)"
  if sysctl -n debug.nvrtd3_state >/dev/null 2>&1; then
    echo "RTD3:            state $(sysctl -n debug.nvrtd3_state) (0 on, 1 off, 2 switching, -1 off for this boot), auto $(sysctl -n debug.nvrtd3_auto), channels $(sysctl -n debug.nvrtd3_channels), lit displays $(sysctl -n debug.nvrtd3_heads), cycles $(sysctl -n debug.nvrtd3_cycles), fails $(sysctl -n debug.nvrtd3_fails), seconds off $(sysctl -n debug.nvrtd3_off_total_s)"
    echo "                 $(sysctl -n debug.nvrtd3_why) | last caller: $(sysctl -n debug.nvrtd3_last_caller)"
  else
    echo "RTD3:            not armed in this boot (no debug.nvrtd3_* sysctls)"
  fi
  echo "lazy switch:     /dev/nvrtd3 $([ -e /dev/nvrtd3 ] && echo present || echo absent)"
  local c; c=$(ioreg -w0 -l -c IOAccelNVRMBridge -r -d 1 | grep IOUserClientCreator | sed -E 's/.*"pid ([0-9]+), ([^"]*)".*/\1 \2/' | sort | uniq -c || true)
  echo "Metal clients:   $(echo "$c" | awk '$1>0 && $1<=4' | wc -l | tr -d ' ') with GPU info only (4 bridges), $(echo "$c" | awk '$1>4' | wc -l | tr -d ' ') with a Vulkan device (8):"
  echo "$c" | awk '$1>4 { n=$1; $1=""; $2=""; sub(/^ +/, ""); printf "                 %s (%d bridges)\n", $0, n }'
}

rebuild_kc() {   # build beside the live collection, check it holds the same kexts, then swap
  local new="$KC.nvrtd3-new" log; log=$(mktemp -t nvrtd3kc)
  local karg=(--allow-missing-kdk); [ -f "$K" ] && karg+=(--kernel "$K")
  local before; before=$(ids "$KC")
  sudo rm -f "$new"
  sudo kmutil create -n aux --volume-root / "${karg[@]}" -B "$KB" -S "$KS" --repository "$EXT" -A "$new" -z >"$log" 2>&1 \
    || { tail -20 "$log"; sudo rm -f "$new"; return 1; }
  sudo test -s "$new" || { echo "kmutil produced no collection"; return 1; }
  local after; after=$(ids "$new")
  local missing; missing=$(comm -23 <(echo "$before") <(echo "$after") || true)
  if [ -n "$missing" ]; then echo "the new collection lacks: $missing"; tail -20 "$log"; sudo rm -f "$new"; return 1; fi
  for id in com.nullmoth.NVRM com.nullmoth.NVAccel; do echo "$after" | grep -Fxq $id || { echo "$id is not in the new collection"; tail -20 "$log"; sudo rm -f "$new"; return 1; }; done
  sudo mv -f "$new" "$KC"
  echo "ok: collection rebuilt ($(echo "$after" | wc -l | tr -d ' ') kexts, same set as before)"
}
put() {   # <source> <destination>: root-owned copy, swapped in place (kmutil skips kexts not owned by root)
  sudo rm -rf "$2.nvrtd3-tmp"; sudo ditto "$1" "$2.nvrtd3-tmp"
  sudo chown -R root:wheel "$2.nvrtd3-tmp"; sudo chmod -R 755 "$2.nvrtd3-tmp"
  sudo rm -rf "$2"; sudo mv "$2.nvrtd3-tmp" "$2"
}
put_plugin() {   # <NVMTLDriver binary> <CodeResources>: install(1) unlinks first - running apps keep what they loaded
  sudo install -o root -g wheel -m 644 "$2" "$GCR"
  sudo install -o root -g wheel -m 755 "$1" "$GX"
  codesign --verify --strict "$GB" || echo "WARNING: the installed plugin bundle seal does not verify"
}

case "${1:-}" in
--status) status ;;
--undo)
  bk=$(ls -d "$BKROOT"/*/ 2>/dev/null | sort -r | head -1 || true); bk=${bk%/}
  [ -n "$bk" ] && [ -d "$bk/NVRM.kext" ] && [ -f "$bk/NVMTLDriver" ] || fail "no backup in $BKROOT"
  sudo -n true || fail "sudo needs a password here"
  echo "restoring from $bk"
  put "$bk/NVRM.kext" "$EXT/NVRM.kext"; put "$bk/NVAccel.kext" "$EXT/NVAccel.kext"
  rebuild_kc || fail "collection rebuild failed; the saved collection is $bk/AuxiliaryKernelExtensions.kc (sudo cp -p it to $KC)"
  put_plugin "$bk/NVMTLDriver" "$bk/CodeResources"
  for a in -nvrtd3=1 -nvrtd3pg=0 +nvfbhotplugpoll=5 +nvfbstandby=1; do bash "$OC" --arg "$a" | tail -1; done
  status; echo "Restart to load the kexts that were there before (apps started from now on already get the old plugin)." ;;
"")
  [ "$(starter)" = TEST ] || fail "this is the EVERYDAY boot; install only from the test starter (macOS NVIDIA TEST)"
  sudo -n true || fail "sudo needs a password here"
  for f in "$B/NVRM.kext/Contents/MacOS/NVRM" "$B/NVAccel.kext/Contents/MacOS/NVAccel" "$B/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"; do
    [ -f "$f" ] || fail "no build: $f (run tools/nvrtd3/build32.sh)"; done
  [ "$(md5k "$EXT/NVRM.kext" NVRM)" = $STOCK_NVRM ] && [ "$(md5k "$EXT/NVAccel.kext" NVAccel)" = $STOCK_ACCEL ] \
    || fail "the installed NVRM/NVAccel are not stock 3.2 (already installed? see --status)"
  [ "$(uuid "$GX")" = $PLUGIN_BEFORE_UUID ] || fail "the installed plugin is not 3.2 + Messages fix ($(uuid "$GX"))"
  for k in NVRM NVAccel; do
    plutil -lint "$B/$k.kext/Contents/Info.plist" >/dev/null || fail "bad Info.plist in $B/$k.kext"
    [ "$(plutil -extract CFBundleVersion raw "$B/$k.kext/Contents/Info.plist")" = "$(plutil -extract CFBundleVersion raw "$EXT/$k.kext/Contents/Info.plist")" ] \
      || fail "$k bundle version differs from the installed kext"
  done
  # the plugin build must be the installed bundle with only the binary (and so the seal) changed
  diff -rq -x NVMTLDriver -x _CodeSignature "$B/NVMTLDriver.bundle" "$GB" >/dev/null || fail "build/nvrtd3-32/NVMTLDriver.bundle is not based on the installed bundle; rebuild"
  newu=$(uuid "$B/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver")
  knows "$ROOT/tools/gpuprefer/gpuprefer.m" "$newu" || fail "tools/gpuprefer/gpuprefer.m does not list the new plugin UUID $newu"
  bk=$BKROOT/$(date +%Y%m%d-%H%M%S); mkdir -p "$bk"
  sudo ditto "$EXT/NVRM.kext" "$bk/NVRM.kext"; sudo ditto "$EXT/NVAccel.kext" "$bk/NVAccel.kext"
  sudo cp -p "$GX" "$bk/NVMTLDriver"; sudo cp -p "$GCR" "$bk/CodeResources"
  sudo cp -p "$KC" "$bk/AuxiliaryKernelExtensions.kc"; sudo chown -R "$(id -un)" "$bk"
  echo "backup: $bk (NVRM $(md5k "$bk/NVRM.kext" NVRM), NVAccel $(md5k "$bk/NVAccel.kext" NVAccel), plugin $(uuid "$bk/NVMTLDriver"))"
  put "$B/NVRM.kext" "$EXT/NVRM.kext"; put "$B/NVAccel.kext" "$EXT/NVAccel.kext"
  if ! rebuild_kc; then
    echo "collection rebuild failed: putting the previous kexts back (the live collection was not replaced)"
    put "$bk/NVRM.kext" "$EXT/NVRM.kext"; put "$bk/NVAccel.kext" "$EXT/NVAccel.kext"; exit 1
  fi
  if [ -f "$GP" ] && ! knows "$GP" "$newu"; then
    echo "== libgpuprefer: adding the new plugin UUID (tools/gpuprefer/install.sh)"
    "$ROOT/tools/gpuprefer/install.sh" | tail -1
  fi
  put_plugin "$B/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" "$B/NVMTLDriver.bundle/Contents/_CodeSignature/CodeResources"
  for a in +nvrtd3=1 +nvrtd3pg=0 -nvfbhotplugpoll=5; do bash "$OC" --arg "$a" | tail -1; done
  status
  echo "NEXT: restart through \"macOS NVIDIA TEST (OpenCore)\" with NO display on the T2000 (dock monitor unplugged), then: tools/nvrtd3/install32.sh --status" ;;
--update)
  # a newer nvrtd3 build over an installed one: the backup of the stock files from the first install stays the way back
  [ "$(starter)" = TEST ] || fail "this is the EVERYDAY boot; update only from the test starter (macOS NVIDIA TEST)"
  sudo -n true || fail "sudo needs a password here"
  bk=$(ls -d "$BKROOT"/*/ 2>/dev/null | sort -r | head -1 || true); bk=${bk%/}
  [ -n "$bk" ] && [ "$(md5k "$bk/NVRM.kext" NVRM)" = $STOCK_NVRM ] || fail "no backup of the stock 3.2 kexts in $BKROOT (use a plain install)"
  [ "$(md5k "$EXT/NVRM.kext" NVRM)" != $STOCK_NVRM ] || fail "stock 3.2 is installed: use a plain install (makes the backup)"
  for k in NVRM NVAccel; do plutil -lint "$B/$k.kext/Contents/Info.plist" >/dev/null || fail "bad Info.plist in $B/$k.kext"; done
  prev=$ROOT/build/nvrtd3-32-prev/$(date +%Y%m%d-%H%M%S); mkdir -p "$prev"   # not in BKROOT: --undo takes the newest dir there
  sudo ditto "$EXT/NVRM.kext" "$prev/NVRM.kext"; sudo ditto "$EXT/NVAccel.kext" "$prev/NVAccel.kext"; sudo chown -R "$(id -un)" "$prev"
  echo "previous nvrtd3 kexts kept in $prev (NVRM $(md5k "$prev/NVRM.kext" NVRM)); stock backup stays $bk"
  put "$B/NVRM.kext" "$EXT/NVRM.kext"; put "$B/NVAccel.kext" "$EXT/NVAccel.kext"
  if ! rebuild_kc; then
    echo "collection rebuild failed: putting the previous kexts back"; put "$prev/NVRM.kext" "$EXT/NVRM.kext"; put "$prev/NVAccel.kext" "$EXT/NVAccel.kext"; exit 1
  fi
  newu=$(uuid "$B/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver")
  if [ "$(uuid "$GX")" != "$newu" ]; then
    knows "$ROOT/tools/gpuprefer/gpuprefer.m" "$newu" || fail "tools/gpuprefer/gpuprefer.m does not list the new plugin UUID $newu"
    [ -f "$GP" ] && ! knows "$GP" "$newu" && "$ROOT/tools/gpuprefer/install.sh" | tail -1
    put_plugin "$B/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" "$B/NVMTLDriver.bundle/Contents/_CodeSignature/CodeResources"
  else echo "plugin unchanged ($newu)"; fi
  status | head -8; echo "Restart through the test starter to load the new kexts." ;;
*) fail "usage: install32.sh [--undo|--status|--update]" ;;
esac
