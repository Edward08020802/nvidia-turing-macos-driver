#!/bin/bash
# NVRMFB.kext 3.2 with the DisplayPort MST fix (build32.sh) <-> the stock nullmoth 3.2 NVRMFB.kext
#   install.sh            install build/nvdpmst32/NVRMFB.kext into /Library/Extensions and rebuild the auxiliary kernel
#                         collection. TEST STARTER ONLY (kern.bootargs nvtest=1). Takes effect at the next restart.
#   install.sh --undo     put the stock 3.2 kext back and rebuild the collection. Works from any boot (the everyday
#                         boot has -nvoff, so NVRMFB never starts there; this is the way back if the test boot fails).
#   install.sh --status   which NVRMFB is on disk / in the collection / loaded
# Touches: /Library/Extensions/NVRMFB.kext and /Library/KernelCollections/AuxiliaryKernelExtensions.kc. Nothing on the
# EFI partition, the system volume, NVRAM, SIP or the kext approval database. The other nullmoth kexts stay as shipped.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NEW=${NEW:-$ROOT/build/nvdpmst32/NVRMFB.kext}   # NEW=build/nvdpmst32-dblbuf/NVRMFB.kext for the double-buffer build
EXT=/Library/Extensions
KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
K=/System/Library/Kernels/kernel
KB=/System/Library/KernelCollections/BootKernelExtensions.kc
KS=/System/Library/KernelCollections/SystemKernelExtensions.kc
STOCK_MD5=a350be3133e19379b5aedd42091de8a9   # NVRMFB from nullmoth-nvidia-3.2.tar.gz
PKG_KEXT=${NULLMOTH32_PKG:-$HOME/Downloads/nullmoth-3.2/x/pkgroot}/Library/Extensions/NVRMFB.kext
BKROOT=$ROOT/build/nvdpmst32-backups
fail() { echo "STOP: $*"; exit 1; }
md5of() { md5 -q "$1/Contents/MacOS/NVRMFB" 2>/dev/null || echo none; }
ids() { kmutil inspect -a x86_64 -A "$1" 2>/dev/null | grep -oE '^[A-Za-z0-9_.-]+\.[A-Za-z0-9_.-]+' | sort -u; }

status() {
  local d; d=$(md5of "$EXT/NVRMFB.kext")
  case "$d" in "$STOCK_MD5") echo "on disk:   stock 3.2 ($d)";; "$(md5of "$NEW")") echo "on disk:   MST build ($d)";; *) echo "on disk:   unknown ($d)";; esac
  echo "collection: $(stat -f '%Sm %z B' "$KC" 2>/dev/null || echo missing)"
  local u; u=$(kmutil showloaded --list-only --bundle-identifier com.nullmoth.NVRMFB 2>/dev/null | grep -oE 'UUID [0-9A-F-]+|<[0-9A-F-]{36}>|[0-9A-F]{8}-[0-9A-F-]{27}' | head -1 || true)
  local un; un=$(dwarfdump --uuid "$NEW/Contents/MacOS/NVRMFB" 2>/dev/null | awk '{print $2}')
  local us; us=$(dwarfdump --uuid "$PKG_KEXT/Contents/MacOS/NVRMFB" 2>/dev/null | awk '{print $2}')
  if [ -z "$u" ]; then echo "loaded:    NVRMFB not loaded in this boot"
  elif [ -n "$un" ] && echo "$u" | grep -q "$un"; then echo "loaded:    MST build ($un)"
  elif [ -n "$us" ] && echo "$u" | grep -q "$us"; then echo "loaded:    stock 3.2 ($us)"
  else echo "loaded:    $u (MST build is ${un:-?}, stock is ${us:-?})"; fi
}

rebuild_kc() {   # build beside the live one, check it, then swap
  local new="$KC.p15-new" log; log=$(mktemp -t p15kc)
  local karg=(--allow-missing-kdk); [ -f "$K" ] && karg+=(--kernel "$K")
  local before; before=$(ids "$KC")
  sudo rm -f "$new"
  sudo kmutil create -n aux --volume-root / "${karg[@]}" -B "$KB" -S "$KS" --repository "$EXT" -A "$new" -z >"$log" 2>&1 \
    || { tail -20 "$log"; sudo rm -f "$new"; return 1; }
  sudo test -s "$new" || { echo "kmutil produced no collection"; return 1; }
  local after; after=$(ids "$new")
  local missing; missing=$(comm -23 <(echo "$before") <(echo "$after") || true)
  if [ -n "$missing" ]; then echo "the new collection lacks: $missing"; tail -20 "$log"; sudo rm -f "$new"; return 1; fi
  echo "$after" | grep -Fxq com.nullmoth.NVRMFB || { echo "com.nullmoth.NVRMFB is not in the new collection"; tail -20 "$log"; sudo rm -f "$new"; return 1; }
  sudo mv -f "$new" "$KC"
  echo "ok: collection rebuilt ($(echo "$after" | wc -l | tr -d ' ') kexts, same set as before)"
}

put_kext() {   # <source kext>: replace /Library/Extensions/NVRMFB.kext, root-owned (kmutil skips kexts not owned by root)
  sudo rm -rf "$EXT/NVRMFB.kext.p15-tmp"
  sudo ditto "$1" "$EXT/NVRMFB.kext.p15-tmp"
  sudo chown -R root:wheel "$EXT/NVRMFB.kext.p15-tmp"; sudo chmod -R 755 "$EXT/NVRMFB.kext.p15-tmp"
  sudo rm -rf "$EXT/NVRMFB.kext"; sudo mv "$EXT/NVRMFB.kext.p15-tmp" "$EXT/NVRMFB.kext"
}

case "${1:-}" in
--status) status ;;
--undo)
  src=""
  for c in "$PKG_KEXT" $(ls -d "$BKROOT"/*/NVRMFB.kext 2>/dev/null | sort -r); do
    [ "$(md5of "$c")" = "$STOCK_MD5" ] && { src=$c; break; }
  done
  [ -n "$src" ] || fail "no stock 3.2 NVRMFB.kext found (package or $BKROOT)"
  [ "$(md5of "$EXT/NVRMFB.kext")" = "$STOCK_MD5" ] && echo "note: the kext on disk is already the stock one; rebuilding the collection anyway"
  put_kext "$src"
  rebuild_kc || fail "collection rebuild failed; the saved collections are in $BKROOT/*/AuxiliaryKernelExtensions.kc (sudo cp -p one to $KC)"
  status; echo "Restart to load the stock kext." ;;
"")
  [ "${NV_ANY_BOOT:-0}" = 1 ] || case " $(sysctl -n kern.bootargs) " in *" nvtest=1 "*) ;; *) fail "this is the EVERYDAY boot; install only from the test starter (macOS NVIDIA TEST)";; esac
  [ -f "$NEW/Contents/MacOS/NVRMFB" ] || fail "no build at $NEW (run tools/nvdpmst/build32.sh)"
  [ "$(md5of "$NEW")" != "$STOCK_MD5" ] || fail "$NEW is the stock binary"
  plutil -lint "$NEW/Contents/Info.plist" >/dev/null || fail "bad Info.plist in $NEW"
  [ "$(plutil -extract CFBundleVersion raw "$NEW/Contents/Info.plist")" = "$(plutil -extract CFBundleVersion raw "$EXT/NVRMFB.kext/Contents/Info.plist")" ] \
    || fail "bundle version differs from the installed kext"
  bk=$BKROOT/$(date +%Y%m%d-%H%M%S); mkdir -p "$bk"
  sudo ditto "$EXT/NVRMFB.kext" "$bk/NVRMFB.kext"; sudo cp -p "$KC" "$bk/AuxiliaryKernelExtensions.kc"
  echo "backup: $bk (kext md5 $(md5of "$bk/NVRMFB.kext"), collection $(stat -f %z "$bk/AuxiliaryKernelExtensions.kc") B)"
  put_kext "$NEW"
  if ! rebuild_kc; then
    echo "collection rebuild failed: putting the previous kext back (the live collection was not replaced)"
    put_kext "$bk/NVRMFB.kext"; exit 1
  fi
  status
  echo "NEXT: restart through \"macOS NVIDIA TEST (OpenCore)\" with the dock + monitor attached, then tools/nvdpmst/check.sh" ;;
*) fail "usage: install32.sh [--undo|--status]" ;;
esac
