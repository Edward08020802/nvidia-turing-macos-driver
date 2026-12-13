#!/bin/bash
# OpenCore settings for the third-party nullmoth NVIDIA driver (2.9) on the P15, INTERNAL EFI/OC.
# RUN BY THE USER, not by Claude: --on lowers macOS security (SIP 0x0A43, AMFI off).
#   oc-nullmoth.sh --show   print the current values, change nothing
#   oc-nullmoth.sh --on     csr-active-config 430A0000; AMFIPass.kext enabled right after Lilu; boot-args: drop nvboot=1,
#                           add nvprobe=0 + nullmoth's args (README "Install - by hand") + gfxrst=4 (WhateverGreen is
#                           loaded) + nvrmsettle=10000 (Turing)
#   oc-nullmoth.sh --on-nometal   as --on, plus -nvaccelnoheadless: with no display on the NVIDIA GPU the Metal plugin stays
#                           withheld, so WindowServer never loads it (the 2.8.1 crash loop). Kernel driver + Vulkan only.
#   oc-nullmoth.sh --off    the inverse: csr 00000000, AMFIPass entry removed, those args removed. Since 2026-11-12 it
#                           does NOT put nvboot=1 back and keeps nvprobe=0: the everyday boot leaves the NVIDIA GPU
#                           alone (our own stack runs from the test starter too).
#   oc-nullmoth.sh --dry-off  print what --off would change, write nothing
#   oc-nullmoth.sh --nvoff  ONE-macOS SETUP (2026-11-12 evening): add nullmoth's own switch -nvoff to the EVERYDAY
#                           boot-args and change nothing else. With it NVRM leaves the card alone (probe returns
#                           NULL; NVRMFB/NVAccel/NVRMAGDC do not start), so the installed driver is active only
#                           when macOS is started through the test starter (EFI/OC-NVTEST, no -nvoff there).
#                           Backup: EFI/OC/config.p15-before-nvoff.plist. SIP/AMFI values stay as they are.
#                           --off refuses while the driver is installed (its kernel collection needs SIP relaxed).
# Backup on first --on: EFI/OC/config.p15-before-nullmoth29.plist (+ IrisXeMetal/build/config_backups).
# One-boot escape without editing anything: add -nvoff to boot-args in the OpenCore picker (nullmoth's own switch).
set -eu
ESP_UUID=03F63831-530C-4C9A-9631-06B9F0CD0EA2
BACKUP=config.p15-before-nullmoth29.plist
mode=${1:-}
case "$mode" in --on|--on-nometal|--off|--dry-off|--nvoff|--show) ;; *) echo "usage: $0 --show | --nvoff | --dry-off | --off"; exit 2 ;; esac
if [ "$mode" = --off ] && [ -d /Library/Extensions/NVRM.kext ]; then
  echo "refused: the nullmoth driver is installed. --off turns SIP back on, and the driver's kernel collection"
  echo "was built for SIP relaxed. Uninstall the driver first, or keep the everyday boot on --nvoff."
  exit 1
fi
# 2026-11-12: user rule "never again on the everyday boot". This script edits the EVERYDAY config (EFI/OC), so the
# two modes that put nullmoth settings there are retired. Stage changes go to the test starter instead.
if [ "$mode" = --on ] || [ "$mode" = --on-nometal ]; then
  echo "refused: the everyday OpenCore config no longer gets nullmoth settings (rule of 2026-11-12)."
  echo "use the test starter: tools/nvtest/nvtest-oc.sh --stage off|1|2   (--show to look)"
  exit 1
fi

mounted_here=0
mp=$(diskutil info "$ESP_UUID" | awk -F': *' '/Mount Point/{print $2}')
if [ -z "$mp" ]; then
  sudo diskutil mount "$ESP_UUID" >/dev/null; mounted_here=1
  mp=$(diskutil info "$ESP_UUID" | awk -F': *' '/Mount Point/{print $2}')
fi
cleanup() { if [ $mounted_here = 1 ]; then sync; sudo diskutil unmount "$ESP_UUID" >/dev/null || true; fi; }
trap cleanup EXIT
OC="$mp/EFI/OC"; C="$OC/config.plist"
[ -f "$C" ] || { echo "no $C"; exit 1; }
if [ "$mode" = --on ] || [ "$mode" = --on-nometal ]; then
  [ -f "$OC/Kexts/AMFIPass.kext/Contents/MacOS/AMFIPass" ] || { echo "no AMFIPass.kext in $OC/Kexts"; exit 1; }
  if [ ! -f "$OC/$BACKUP" ]; then
    sudo cp "$C" "$OC/$BACKUP"
    mkdir -p $HOME/IrisXeMetal/build/config_backups
    cp "$C" $HOME/IrisXeMetal/build/config_backups/$BACKUP
    echo "backup: $OC/$BACKUP"
  fi
fi
if [ "$mode" = --nvoff ] && [ ! -f "$OC/config.p15-before-nvoff.plist" ]; then
  sudo cp "$C" "$OC/config.p15-before-nvoff.plist"
  mkdir -p $HOME/NvidiaTuringDriver/build/esp_backups
  cp "$C" $HOME/NvidiaTuringDriver/build/esp_backups/config.p15-before-nvoff.plist
  echo "backup: $OC/config.p15-before-nvoff.plist"
fi
TMP=$(mktemp)
python3 -I - "$C" "$TMP" "$mode" <<'EOF'
import plistlib, sys
src, dst, mode = sys.argv[1:4]
c = plistlib.load(open(src, 'rb'))
nv = c['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82']
add = c['Kernel']['Add']
OURS = ['nvprobe=0', 'nvfb=1', 'nvaccel=1', 'nvfbheads=4', '-nvkmsnosmooth', 'amfi_get_out_of_my_way=0x1',
        'amfi=0x80', 'ipc_control_port_options=0', 'gfxrst=4', 'nvrmsettle=10000']
def show(tag):
    print(tag, 'csr-active-config:', bytes(nv.get('csr-active-config', b'')).hex())
    print(tag, 'boot-args:', nv['boot-args'])
    print(tag, 'AMFIPass in Kernel>Add:', [(i, k['Enabled']) for i, k in enumerate(add) if k['BundlePath'] == 'AMFIPass.kext'])
show('now:')
if mode == '--show':
    sys.exit(0)
if mode == '--nvoff':
    a = nv['boot-args'].split()
    if '-nvoff' not in a:
        a.append('-nvoff')
    nv['boot-args'] = ' '.join(a)
    show('new:')
    plistlib.dump(c, open(dst, 'wb'), sort_keys=False)
    sys.exit(0)
args = [a for a in nv['boot-args'].split() if a not in OURS and a not in ('nvboot=1', 'nvboot=0', '-nvoff', '-nvaccelnoheadless')]
add[:] = [k for k in add if k['BundlePath'] != 'AMFIPass.kext']
if mode in ('--on', '--on-nometal'):
    args += OURS + (['-nvaccelnoheadless'] if mode == '--on-nometal' else [])
    nv['csr-active-config'] = bytes.fromhex('430a0000')
    lilu = next(i for i, k in enumerate(add) if k['BundlePath'] == 'Lilu.kext')
    e = dict(add[lilu])
    e.update(BundlePath='AMFIPass.kext', ExecutablePath='Contents/MacOS/AMFIPass', PlistPath='Contents/Info.plist',
             Comment='AMFIPass (nullmoth)', Enabled=True, MinKernel='', MaxKernel='')
    add.insert(lilu + 1, e)
else:
    args += ['nvprobe=0']
    nv['csr-active-config'] = bytes.fromhex('00000000')
nv['boot-args'] = ' '.join(args)
show('new:')
plistlib.dump(c, open(dst, 'wb'), sort_keys=False)
EOF
if [ "$mode" = --dry-off ]; then
  plutil -lint "$TMP" >/dev/null && echo "dry run: nothing written"
elif [ "$mode" != --show ]; then
  plutil -lint "$TMP" >/dev/null
  sudo cp "$TMP" "$C"
  echo "done ($mode); reboot to apply"
fi
rm -f "$TMP"
