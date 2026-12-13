#!/bin/bash
# Install NVWakeProbe.kext (run tools/nvwakeprobe/build.sh first) on the internal EFI partition, TEST STARTER only.
# Run it from a test-starter boot (tools/nvtest/nvtest-oc.sh --where must say TEST).
#
#   install.sh               Kernel>Add entry in EFI/OC-NVTEST/config.plist (never in the everyday config).
#   install.sh --uninstall   remove the entry and delete the kext folders.
#   install.sh --status      show where it is installed (changes nothing).
#
# The kext FOLDER is copied to both EFI/OC/Kexts and EFI/OC-NVTEST/Kexts: nvtest-oc.sh --refresh mirrors
# EFI/OC into EFI/OC-NVTEST with --delete, and OpenCore halts on an injected kext whose folder is missing.
# A folder without a Kernel>Add entry is inert, so the everyday boot is unchanged.
# Backups before the first change: config.before-nvwakeprobe.plist next to each config (+ build/esp_backups).
# The EFI partition is unmounted again when the script ends. One boot without the probe: boot-arg -nvwpoff.
# After the reboot: tools/nvwakeprobe/status.sh
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=$ROOT/build/nvwakeprobe
ESP_UUID=03F63831-530C-4C9A-9631-06B9F0CD0EA2
BACKUP=config.before-nvwakeprobe.plist
PB=/usr/libexec/PlistBuddy
mode=${1:-}
case "$mode" in ""|--uninstall|--status) ;; *) sed -n '2,14p' "$0"; exit 2 ;; esac

if [ -z "$mode" ] && ! sysctl -n kern.bootargs | grep -q 'nvtest=1'; then
  echo "this is not a test-starter boot (no nvtest=1 in the boot-args): not installing"; exit 1
fi
mounted_here=0
mp=$(diskutil info "$ESP_UUID" | awk -F': *' '/Mount Point/{print $2}')
if [ -z "$mp" ]; then
  sudo diskutil mount "$ESP_UUID" >/dev/null; mounted_here=1
  mp=$(diskutil info "$ESP_UUID" | awk -F': *' '/Mount Point/{print $2}')
fi
cleanup() { if [ $mounted_here = 1 ]; then sync; sudo diskutil unmount "$ESP_UUID" >/dev/null || true; fi; }
trap cleanup EXIT
EVERY="$mp/EFI/OC"; TEST="$mp/EFI/OC-NVTEST"
[ -f "$EVERY/config.plist" ] || { echo "no $EVERY/config.plist"; exit 1; }
[ -f "$TEST/config.plist" ] || { echo "no $TEST/config.plist (test starter missing: tools/nvtest/nvtest-oc.sh --deploy)"; exit 1; }

entry_index() {   # index of the NVWakeProbe entry in Kernel>Add of config $1, or nothing
  local c=$1 i=0
  while $PB -c "Print :Kernel:Add:$i:BundlePath" "$c" >/dev/null 2>&1; do
    [ "$($PB -c "Print :Kernel:Add:$i:BundlePath" "$c")" = NVWakeProbe.kext ] && { echo $i; return; }
    i=$((i+1))
  done
}
count_entries() { local c=$1 i=0; while $PB -c "Print :Kernel:Add:$i:BundlePath" "$c" >/dev/null 2>&1; do i=$((i+1)); done; echo $i; }

status() {
  for d in "$EVERY" "$TEST"; do
    i=$(entry_index "$d/config.plist")
    echo "$(basename "$d"): folder $([ -d "$d/Kexts/NVWakeProbe.kext" ] && echo present || echo absent), config entry $([ -n "$i" ] && echo "yes (#$i, Enabled=$($PB -c "Print :Kernel:Add:$i:Enabled" "$d/config.plist"))" || echo no)"
  done
}

add_entry() {   # $1 = OC dir
  local d=$1 c=$1/config.plist
  if [ ! -f "$d/$BACKUP" ]; then
    sudo cp "$c" "$d/$BACKUP"
    mkdir -p "$ROOT/build/esp_backups"; cp "$c" "$ROOT/build/esp_backups/$(basename "$d")-$BACKUP"
    echo "backup: $d/$BACKUP (+ build/esp_backups/$(basename "$d")-$BACKUP)"
  fi
  if [ -z "$(entry_index "$c")" ]; then
    n=$(count_entries "$c")     # a Lilu plugin has to come after Lilu.kext; the end guarantees that
    sudo $PB -c "Add :Kernel:Add:$n dict" \
      -c "Add :Kernel:Add:$n:Arch string x86_64" \
      -c "Add :Kernel:Add:$n:BundlePath string NVWakeProbe.kext" \
      -c "Add :Kernel:Add:$n:Comment string 'NVIDIA wake probe: checks the VRAM save file pages before they are freed (tools/nvwakeprobe)'" \
      -c "Add :Kernel:Add:$n:Enabled bool true" \
      -c "Add :Kernel:Add:$n:ExecutablePath string Contents/MacOS/NVWakeProbe" \
      -c "Add :Kernel:Add:$n:MaxKernel string" \
      -c "Add :Kernel:Add:$n:MinKernel string" \
      -c "Add :Kernel:Add:$n:PlistPath string Contents/Info.plist" "$c"
  fi
  plutil -lint "$c"
  sudo find "$d" -maxdepth 1 -name '._*' -type f -delete
}

remove_entry() {
  local c=$1/config.plist i
  i=$(entry_index "$c")
  [ -n "$i" ] && { sudo $PB -c "Delete :Kernel:Add:$i" "$c"; plutil -lint "$c"; echo "removed entry from $c"; }
  return 0
}

case "$mode" in
  --status) status; exit 0 ;;
  --uninstall)
    remove_entry "$TEST"; remove_entry "$EVERY"
    sudo rm -rf "$TEST/Kexts/NVWakeProbe.kext" "$EVERY/Kexts/NVWakeProbe.kext"
    cp "$TEST/config.plist" "$ROOT/boot/nvtest/config.plist" 2>/dev/null || true
    status; echo "uninstalled; reboot to unload the kext"; exit 0 ;;
esac

[ -e "$OUT/NVWakeProbe.kext" ] || { echo "missing $OUT/NVWakeProbe.kext (run build.sh)"; exit 1; }
for d in "$EVERY" "$TEST"; do
  sudo rm -rf "$d/Kexts/NVWakeProbe.kext"
  COPYFILE_DISABLE=1 sudo cp -R "$OUT/NVWakeProbe.kext" "$d/Kexts/"
  sudo find "$d/Kexts/NVWakeProbe.kext" -name '._*' -type f -delete
  cmp "$OUT/NVWakeProbe.kext/Contents/MacOS/NVWakeProbe" "$d/Kexts/NVWakeProbe.kext/Contents/MacOS/NVWakeProbe"
done
add_entry "$TEST"
mkdir -p "$ROOT/boot/nvtest"; cp "$TEST/config.plist" "$ROOT/boot/nvtest/config.plist"
status
echo "installed; reboot through the TEST starter, then: tools/nvwakeprobe/status.sh"
