#!/bin/bash
# nvrtd3: runtime power-off of the Quadro T2000 (tools/nvrtd3/build.sh, HANDOFF.md 2026-11-27) <-> stock nullmoth 2.9
#   install.sh            install build/nvrtd3/{NVRM.kext,NVAccel.kext} into /Library/Extensions and NVMTLDriver.bundle into
#                         /Library/GPUBundles, rebuild the auxiliary kernel collection, and set the TEST starter's boot-args
#                         (+nvrtd3=1 +nvrtd3pg=0 -nvfbhotplugpoll=5). TEST STARTER ONLY (kern.bootargs nvtest=1).
#                         Takes effect at the next restart through "macOS NVIDIA TEST (OpenCore)".
#   install.sh --undo     put back what was installed before (newest backup), rebuild the collection, and take the
#                         boot-args back out of the test config. Works from any boot.
#   install.sh --status   what is on disk / loaded, and the debug.nvrtd3_* state
# The patched code runs only with nvrtd3=1 on the boot line: the everyday boot loads the same files and behaves as before
# (checked in the source: every new path is behind that boot-arg; the plugin's lazy device reads kern.bootargs, or - when a
# sandbox refuses that sysctl - looks for /dev/nvrtd3, which NVRM creates only with nvrtd3=1).
# Touches: /Library/Extensions/{NVRM,NVAccel}.kext, /Library/GPUBundles/NVMTLDriver.bundle,
# /Library/KernelCollections/AuxiliaryKernelExtensions.kc, and EFI/OC-NVTEST/config.plist through tools/nvtest/nvtest-oc.sh.
# Not: the everyday EFI/OC, the system volume, NVRAM, SIP, NVRMFB (stays the local MST build).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
B=$ROOT/build/nvrtd3
EXT=/Library/Extensions
GB=/Library/GPUBundles/NVMTLDriver.bundle
KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
K=/System/Library/Kernels/kernel
KB=/System/Library/KernelCollections/BootKernelExtensions.kc
KS=/System/Library/KernelCollections/SystemKernelExtensions.kc
BKROOT=$ROOT/build/nvrtd3-backups
OC=$ROOT/tools/nvtest/nvtest-oc.sh
STOCK_NVRM=0075a2ccce943eca8bc4f4a1754756ed; STOCK_ACCEL=41c872c03924e1f6b59cebe224cd52aa; STOCK_PLUGIN=1f8dce7ef42722fc91daff7ec965c59e
fail() { echo "STOP: $*"; exit 1; }
md5k() { md5 -q "$1/Contents/MacOS/$2" 2>/dev/null || echo none; }
ids() { kmutil inspect -a x86_64 -A "$1" 2>/dev/null | grep -oE '^[A-Za-z0-9_.-]+\.[A-Za-z0-9_.-]+' | sort -u; }
starter() { if sysctl -n kern.bootargs | tr ' ' '\n' | grep -qx nvtest=1; then echo TEST; else echo EVERYDAY; fi; }
what() { case "$1" in "$2") echo "stock 2.9 ($1)";; "$3") echo "nvrtd3 build ($1)";; *) echo "other ($1)";; esac; }

status() {
  echo "NVRM on disk:    $(what "$(md5k "$EXT/NVRM.kext" NVRM)" $STOCK_NVRM "$(md5k "$B/NVRM.kext" NVRM)")"
  echo "NVAccel on disk: $(what "$(md5k "$EXT/NVAccel.kext" NVAccel)" $STOCK_ACCEL "$(md5k "$B/NVAccel.kext" NVAccel)")"
  echo "plugin on disk:  $(what "$(md5k "$GB" NVMTLDriver)" $STOCK_PLUGIN "$(md5k "$B/NVMTLDriver.bundle" NVMTLDriver)")"
  echo "collection:      $(stat -f '%Sm %z B' "$KC" 2>/dev/null || echo missing)"
  echo "this boot:       $(starter) starter, boot-args $(sysctl -n kern.bootargs | tr ' ' '\n' | grep -E '^nvrtd3' | tr '\n' ' ' || true)"
  if sysctl -n debug.nvrtd3_state >/dev/null 2>&1; then
    echo "RTD3:            state $(sysctl -n debug.nvrtd3_state) (0 on, 1 off, 2 switching, -1 off for this boot), auto $(sysctl -n debug.nvrtd3_auto), channels $(sysctl -n debug.nvrtd3_channels), lit displays $(sysctl -n debug.nvrtd3_heads), cycles $(sysctl -n debug.nvrtd3_cycles), fails $(sysctl -n debug.nvrtd3_fails), seconds off $(sysctl -n debug.nvrtd3_off_total_s)"
    echo "                 $(sysctl -n debug.nvrtd3_why) | last caller: $(sysctl -n debug.nvrtd3_last_caller)"
  else
    echo "RTD3:            not armed in this boot (no debug.nvrtd3_* sysctls)"
  fi
  # sandboxes that list their sysctls (Chromium's GPU process, Firefox's GPU/media processes) cannot read the boot line;
  # NVRM publishes /dev/nvrtd3 for them while nvrtd3=1 (checked 2026-11-29 with their own profiles: HANDOFF)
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

case "${1:-}" in
--status) status ;;
--undo)
  bk=$(ls -d "$BKROOT"/*/ 2>/dev/null | sort -r | head -1 || true); bk=${bk%/}
  [ -n "$bk" ] && [ -d "$bk/NVRM.kext" ] || fail "no backup in $BKROOT"
  echo "restoring from $bk"
  put "$bk/NVRM.kext" "$EXT/NVRM.kext"; put "$bk/NVAccel.kext" "$EXT/NVAccel.kext"; put "$bk/NVMTLDriver.bundle" "$GB"
  rebuild_kc || fail "collection rebuild failed; the saved collection is $bk/AuxiliaryKernelExtensions.kc (sudo cp -p it to $KC)"
  for a in -nvrtd3=1 -nvrtd3pg=0 +nvfbhotplugpoll=5; do bash "$OC" --arg "$a" | tail -1; done
  status; echo "Restart to load what was there before." ;;
"")
  case " $(sysctl -n kern.bootargs) " in *" nvtest=1 "*) ;; *) fail "this is the EVERYDAY boot; install only from the test starter (macOS NVIDIA TEST)";; esac
  for f in "$B/NVRM.kext/Contents/MacOS/NVRM" "$B/NVAccel.kext/Contents/MacOS/NVAccel" "$B/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"; do
    [ -f "$f" ] || fail "no build: $f (run tools/nvrtd3/build.sh)"; done
  for k in NVRM NVAccel; do
    plutil -lint "$B/$k.kext/Contents/Info.plist" >/dev/null || fail "bad Info.plist in $B/$k.kext"
    [ "$(plutil -extract CFBundleVersion raw "$B/$k.kext/Contents/Info.plist")" = "$(plutil -extract CFBundleVersion raw "$EXT/$k.kext/Contents/Info.plist")" ] \
      || fail "$k bundle version differs from the installed kext"
  done
  # the plugin must be the installed bundle plus our binary (the bundle carries the 11-20 translator fix)
  diff -rq -x NVMTLDriver -x _CodeSignature "$B/NVMTLDriver.bundle" "$GB" >/dev/null || fail "build/nvrtd3/NVMTLDriver.bundle is not based on the installed bundle; rebuild"
  bk=$BKROOT/$(date +%Y%m%d-%H%M%S); mkdir -p "$bk"
  sudo ditto "$EXT/NVRM.kext" "$bk/NVRM.kext"; sudo ditto "$EXT/NVAccel.kext" "$bk/NVAccel.kext"; sudo ditto "$GB" "$bk/NVMTLDriver.bundle"
  sudo cp -p "$KC" "$bk/AuxiliaryKernelExtensions.kc"; sudo chown -R "$(id -un)" "$bk"
  echo "backup: $bk (NVRM $(md5k "$bk/NVRM.kext" NVRM), NVAccel $(md5k "$bk/NVAccel.kext" NVAccel), plugin $(md5k "$bk/NVMTLDriver.bundle" NVMTLDriver))"
  put "$B/NVRM.kext" "$EXT/NVRM.kext"; put "$B/NVAccel.kext" "$EXT/NVAccel.kext"
  if ! rebuild_kc; then
    echo "collection rebuild failed: putting the previous kexts back (the live collection was not replaced)"
    put "$bk/NVRM.kext" "$EXT/NVRM.kext"; put "$bk/NVAccel.kext" "$EXT/NVAccel.kext"; exit 1
  fi
  put "$B/NVMTLDriver.bundle" "$GB"
  for a in +nvrtd3=1 +nvrtd3pg=0 -nvfbhotplugpoll=5; do bash "$OC" --arg "$a" | tail -1; done
  status
  echo "NEXT: restart through \"macOS NVIDIA TEST (OpenCore)\" (no dock), then: tools/nvrtd3/install.sh --status" ;;
*) fail "usage: install.sh [--undo|--status]" ;;
esac
