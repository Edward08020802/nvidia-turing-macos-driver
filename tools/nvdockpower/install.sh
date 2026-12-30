#!/bin/bash
# The dock power build (build.sh -> build/nvdockpower/out) <-> what is installed now.
#   install.sh --check      build a kernel collection with the new kexts beside everything (build/nvdockpower/check), compare it with
#                           the live one, delete it again. Changes nothing on the system.
#   install.sh              back up, put NVRM/NVAccel/NVRMFB into /Library/Extensions, rebuild the auxiliary collection. Used from the
#                           next restart; one file set for both starters. The change stays OFF until `install.sh --on`.
#   install.sh --on|--off   switch it live (both sysctls; back to off at a restart unless the boot line has nvdockce=1)
#   install.sh --undo       put the newest backup back and rebuild the collection (any starter), then restart
#   install.sh --status
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); D=$(cd "$HERE/../.." && pwd); N=${N:-$D/build/nvdockpower/out}; [[ $N = /* ]] || N=$PWD/$N; BK=$D/build/nvdockpower/backups
EXT=/Library/Extensions; KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
KARG=(--allow-missing-kdk --kernel /System/Library/Kernels/kernel -B /System/Library/KernelCollections/BootKernelExtensions.kc -S /System/Library/KernelCollections/SystemKernelExtensions.kc)
KEXTS="NVRM NVAccel NVRMFB"
fail() { echo "STOP: $*"; exit 1; }
u() { dwarfdump --uuid "$1/Contents/MacOS/$2" 2>/dev/null | awk '{print $2}'; }
ids() { kmutil inspect -a x86_64 -A "$1" 2>/dev/null | grep -oE '^[A-Za-z0-9_.-]+\.[A-Za-z0-9_.-]+' | sort -u; }
make_kc() { # <repository> <new collection>: built beside the live one and must hold the same kexts
  local log; log=$(mktemp -t dockkc); sudo rm -f "$2"
  sudo kmutil create -n aux --volume-root / "${KARG[@]}" --repository "$1" -A "$2" -z >"$log" 2>&1 || { tail -20 "$log"; sudo rm -f "$2"; return 1; }
  sudo test -s "$2" || { echo "kmutil made no collection"; tail "$log"; return 1; }
  local gone; gone=$(comm -23 <(ids "$KC") <(ids "$2")); [ -z "$gone" ] || { echo "the new collection lacks: $gone"; tail -20 "$log"; sudo rm -f "$2"; return 1; }
  echo "ok: links against this kernel, $(ids "$2" | wc -l | tr -d ' ') kexts, the same set as the live collection"; }
put() { sudo rm -rf "$2.p15-tmp"; sudo ditto "$1" "$2.p15-tmp"; sudo chown -R root:wheel "$2.p15-tmp"; sudo chmod -R 755 "$2.p15-tmp"; sudo rm -rf "$2"; sudo mv "$2.p15-tmp" "$2"; }
ready() { for k in $KEXTS; do [ -f "$N/$k.kext/Contents/MacOS/$k" ] || fail "no build (run build.sh)"
    [ "$(plutil -extract CFBundleVersion raw "$N/$k.kext/Contents/Info.plist")" = "$(plutil -extract CFBundleVersion raw "$EXT/$k.kext/Contents/Info.plist")" ] || fail "$k: other version than installed"; done
  sudo -n true || fail "sudo needs a password here"; }
status() { for k in $KEXTS; do printf '%-8s on disk %s  loaded %s  build %s\n' $k "$(u "$EXT/$k.kext" $k)" "$(kextstat 2>/dev/null | awk -v b=com.nullmoth.$k '$6==b{print $8}')" "$(u "$N/$k.kext" $k)"; done
  sysctl debug.nvaccel_scanout_ce debug.nvrmfb_dblbuf_quiet debug.nvaccel_scanout_ce_frames debug.nvaccel_scanout_ce_fails 2>/dev/null || echo "switches: not in the loaded driver"
  sysctl debug.nvaccel_iop_blank debug.nvaccel_iop_copy_skip debug.nvaccel_scanout_ce_stale_avoided debug.nvaccel_scanout_ce_lock_waits debug.nvaccel_scanout_ce_lock_misses debug.nvaccel_scanout_ce_lock_us_max 2>/dev/null || echo "black-flash fix: not in the loaded driver"; }
case "${1:-}" in
--check) ready; C=$D/build/nvdockpower/check; sudo rm -rf "$C"; mkdir -p "$C"; sudo ditto "$EXT" "$C/Extensions"
  for k in $KEXTS; do put "$N/$k.kext" "$C/Extensions/$k.kext"; done
  rc=0; make_kc "$C/Extensions" "$C/aux.kc" || rc=1; sudo rm -rf "$C"; exit $rc ;;
"") ready; b=$BK/$(date +%Y%m%d-%H%M%S); mkdir -p "$b"; for k in $KEXTS; do sudo ditto "$EXT/$k.kext" "$b/$k.kext"; done; sudo cp -p "$KC" "$b/"; echo "backup: $b"
  for k in $KEXTS; do put "$N/$k.kext" "$EXT/$k.kext"; done
  if make_kc "$EXT" "$KC.p15-new"; then sudo mv -f "$KC.p15-new" "$KC"; else for k in $KEXTS; do put "$b/$k.kext" "$EXT/$k.kext"; done; fail "previous kexts put back, live collection untouched"; fi
  status; echo "Restart to load it, then: install.sh --on" ;;
--undo) b=$(ls -d "$BK"/*/ 2>/dev/null | sort | tail -1); [ -n "$b" ] || fail "no backup"; for k in $KEXTS; do put "${b%/}/$k.kext" "$EXT/$k.kext"; done
  make_kc "$EXT" "$KC.p15-new" && sudo mv -f "$KC.p15-new" "$KC" || fail "saved collection: ${b}AuxiliaryKernelExtensions.kc"; status; echo "Restart to load it." ;;
--on|--off) v=0; [ "$1" = --on ] && v=1; sudo sysctl -w debug.nvrmfb_dblbuf_quiet=$v debug.nvaccel_scanout_ce=$v ;;
--status) status ;;
*) sed -n 2,11p "$0"; exit 2 ;;
esac
