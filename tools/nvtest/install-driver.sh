#!/bin/bash
# Install the nullmoth NVIDIA driver (2.9) for the ONE-macOS setup of 2026-11-12:
#   - there is one macOS; the driver's kexts live in /Library/Extensions like nullmoth requires
#   - the EVERYDAY OpenCore config carries -nvoff, so the driver leaves the GPU alone on everyday boots
#   - the TEST starter (EFI/OC-NVTEST, blue picker) has no -nvoff: the driver runs only there
# RUN BY THE USER, and only from a boot through the test starter. It refuses otherwise.
#   install-driver.sh            checks, firmware from the kept backup, then nullmoth's own install.sh
#   install-driver.sh --check    only the checks, changes nothing
set -eu
PKG=$HOME/Downloads/nullmoth-2.9/pkgroot
FWBK=/Library/NullMoth/backup-20261112-090228.R9gPvH/nvfw
ESP_UUID=03F63831-530C-4C9A-9631-06B9F0CD0EA2
fail() { echo "STOP: $*"; exit 1; }

ba=" $(sysctl -n kern.bootargs) "
case "$ba" in *" nvtest=1 "*) echo "ok: this boot came through the TEST starter" ;;
  *) fail "this is the EVERYDAY boot. Restart, pick \"macOS NVIDIA TEST (OpenCore)\" in the first menu, then run this again." ;; esac
case "$ba" in *" -nvoff "*) fail "this boot has -nvoff; the test config should not" ;; esac
csrutil status | grep -q "Filesystem Protections: disabled" || fail "SIP filesystem protection is on; the installer cannot write its kernel collection"

mounted_here=0
mp=$(diskutil info "$ESP_UUID" | awk -F': *' '/Mount Point/{print $2}')
if [ -z "$mp" ]; then
  sudo diskutil mount "$ESP_UUID" >/dev/null; mounted_here=1
  mp=$(diskutil info "$ESP_UUID" | awk -F': *' '/Mount Point/{print $2}')
fi
ev=$(python3 -I -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]["boot-args"])' "$mp/EFI/OC/config.plist")
if [ $mounted_here = 1 ]; then sudo diskutil unmount "$ESP_UUID" >/dev/null || true; fi
case " $ev " in *" -nvoff "*) echo "ok: the everyday config has -nvoff (driver stays off there)" ;;
  *) fail "the everyday OpenCore config has no -nvoff. Run tools/nullmoth/oc-nullmoth.sh --nvoff first." ;; esac

[ -x "$PKG/install.sh" ] || fail "no installer at $PKG"
( cd "$PKG" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1 ) && echo "ok: package files match SHA256SUMS" || fail "package files do not match SHA256SUMS"
sudo test -d "$FWBK/nvidia/620.70.06" || fail "kept firmware not found at $FWBK (the installer would download 550 MB from NVIDIA instead; run it by hand if you want that)"
echo "ok: GPU firmware is available from the kept backup"

if [ "${1:-}" = --check ]; then echo "all checks passed; nothing changed"; exit 0; fi

if [ ! -d /Library/NullMoth/nvfw ]; then
  sudo mkdir -p /Library/NullMoth
  sudo ditto "$FWBK" /Library/NullMoth/nvfw
  sudo chown -R root:wheel /Library/NullMoth/nvfw
  echo "firmware copied to /Library/NullMoth/nvfw (the installer verifies its hashes)"
fi
cd "$PKG" && sudo ./install.sh
echo
echo "NEXT: restart and pick \"macOS NVIDIA TEST (OpenCore)\" again. The start takes about a minute (driver's boot hold)."
echo "After login: ~/NvidiaTuringDriver/tools/nullmoth/check.sh"
echo "A normal restart (first menu left alone) gives the everyday boot with the driver off."
