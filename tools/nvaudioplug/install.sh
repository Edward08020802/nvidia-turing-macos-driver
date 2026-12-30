#!/bin/bash
# P15AudioPlug.kext (build.sh) <-> /Library/Extensions and the auxiliary kernel collection. One file set for BOTH starters.
#   install.sh --check    build a collection with the new kext beside everything (build/nvaudioplug/check), compare it with the live
#                         one, delete it again. Changes nothing on the system.
#   install.sh            back up the collection, add the kext, rebuild. Used from the next restart.
#   install.sh --undo     take the kext out and rebuild (any starter), then restart
#   install.sh --status   on disk / loaded / what each NVIDIA output reports
# Without touching files: boot-arg -p15apoff (nvtest-oc.sh --arg) makes the kext attach to nothing.
set -euo pipefail
D=$(cd "$(dirname "$0")/../.." && pwd); B=$D/build/nvaudioplug; NEW=$B/P15AudioPlug.kext; N=P15AudioPlug; ID=org.irisxemetal.$N
EXT=/Library/Extensions; KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
KARG=(--allow-missing-kdk --kernel /System/Library/Kernels/kernel -B /System/Library/KernelCollections/BootKernelExtensions.kc -S /System/Library/KernelCollections/SystemKernelExtensions.kc)
fail() { echo "STOP: $*"; exit 1; }
ids() { kmutil inspect -a x86_64 -A "$1" 2>/dev/null | grep -oE '^[A-Za-z0-9_.-]+\.[A-Za-z0-9_.-]+' | sort -u; }
u() { dwarfdump --uuid "$1/Contents/MacOS/$N" 2>/dev/null | awk '{print $2}'; }
make_kc() { # <repository> <new collection> <with|without>: the live set plus/minus only this kext, or nothing is kept
  local log want; log=$(mktemp -t apkc); sudo rm -f "$2"
  sudo kmutil create -n aux --volume-root / "${KARG[@]}" --repository "$1" -A "$2" -z >"$log" 2>&1 || { tail -20 "$log"; sudo rm -f "$2"; return 1; }
  sudo test -s "$2" || { echo "kmutil made no collection"; tail "$log"; return 1; }
  want=$(ids "$KC" | grep -Fxv "$ID" || true); [ "$3" = without ] || want=$(printf '%s\n%s\n' "$want" "$ID" | sort -u)
  [ "$want" = "$(ids "$2")" ] || { echo "the new collection is not the live set $3 $N:"; diff <(echo "$want") <(ids "$2") || true; tail -20 "$log"; sudo rm -f "$2"; return 1; }
  echo "ok: links against this kernel, $(ids "$2" | wc -l | tr -d ' ') kexts = the live set $3 $N"; }
put() { sudo rm -rf "$2.p15-tmp"; sudo ditto "$1" "$2.p15-tmp"; sudo chown -R root:wheel "$2.p15-tmp"; sudo chmod -R 755 "$2.p15-tmp"; sudo rm -rf "$2"; sudo mv "$2.p15-tmp" "$2"; }
ready() { sudo -n true || fail "sudo needs a password here"; local b; b=$(pgrep -fl 'kmutil create|kextcache' || true); [ -z "$b" ] || fail "another install is running: $b"; }
status() { printf 'on disk %s  build %s  loaded %s\n' "$(u "$EXT/$N.kext")" "$(u "$NEW")" "$(kextstat 2>/dev/null | awk -v b=$ID '$6==b{print $8}')"
  ioreg -w0 -rc $N -d1 | grep -E 'P15AP-' | sed 's/^ *//' || true; }
case "${1:-}" in
--check) ready; [ -f "$NEW/Contents/MacOS/$N" ] || fail "no build (run build.sh)"; C=$B/check; sudo rm -rf "$C"; mkdir -p "$C"; sudo ditto "$EXT" "$C/Extensions"
  put "$NEW" "$C/Extensions/$N.kext"; rc=0; make_kc "$C/Extensions" "$C/aux.kc" with || rc=1; sudo rm -rf "$C"; exit $rc ;;
"") ready; [ -f "$NEW/Contents/MacOS/$N" ] || fail "no build (run build.sh)"; b=$B/backups/$(date +%Y%m%d-%H%M%S); mkdir -p "$b"; sudo cp -p "$KC" "$b/"
  [ ! -d "$EXT/$N.kext" ] || sudo ditto "$EXT/$N.kext" "$b/$N.kext"; echo "backup: $b"; put "$NEW" "$EXT/$N.kext"
  if make_kc "$EXT" "$KC.p15-new" with; then sudo mv -f "$KC.p15-new" "$KC"; else sudo rm -rf "$EXT/$N.kext"; [ ! -d "$b/$N.kext" ] || put "$b/$N.kext" "$EXT/$N.kext"; fail "taken out again, live collection untouched"; fi
  status; echo "Restart to load it (test starter first)." ;;
--undo) ready; sudo rm -rf "$EXT/$N.kext"; make_kc "$EXT" "$KC.p15-new" without && sudo mv -f "$KC.p15-new" "$KC" || fail "saved collections: $B/backups"; status; echo "Restart to drop it." ;;
--status) status ;;
*) sed -n 2,9p "$0"; exit 2 ;;
esac
