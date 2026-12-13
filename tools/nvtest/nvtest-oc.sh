#!/bin/bash
# NVIDIA TEST STARTER: a second OpenCore on the internal EFI partition, in EFI/OC-NVTEST, started by its own
# systemd-boot entry (loader/entries/nvtest.conf, "macOS NVIDIA TEST (OpenCore)"). The everyday OpenCore (EFI/OC,
# loader/entries/opencore.conf, the systemd-boot default) is never written by this script.
# Rule since 2026-11-12: all NVIDIA driver work (nullmoth, SIP/AMFI-relaxed boots, stage changes) happens from a
# boot through this starter. `--where` tells which starter the running macOS came through.
#
#   nvtest-oc.sh --where            everyday or test boot? (reads kern.bootargs, changes nothing, no sudo)
#   nvtest-oc.sh --show             print the test config's values and how it differs from the everyday config
#   nvtest-oc.sh --deploy           create EFI/OC-NVTEST from EFI/OC + the loader entry. The test config is the
#                                   everyday config AS IT IS NOW plus: blue picker (ConsoleAttributes 31),
#                                   InstanceIdentifier NVTEST, AllowSetDefault false, NVRAM WriteFlash false, boot-arg
#                                   nvtest=1. It does not set SIP/AMFI values itself: it refuses unless the
#                                   source config already carries the nullmoth settings.
#   nvtest-oc.sh --refresh          re-copy kexts/ACPI/drivers/OpenCore.efi from EFI/OC, keep the test config
#   nvtest-oc.sh --stage off        test config boot-args: accelerator off (no nvaccel=1)
#   nvtest-oc.sh --stage 1          nvaccel=1 -nvaccelnoheadless (kernel driver + Vulkan, Metal plugin withheld)
#   nvtest-oc.sh --stage 2          nvaccel=1 (Metal plugin offered to apps)
#   nvtest-oc.sh --arg +X | -X      add / remove one extra boot-arg X in the TEST config only (e.g. +nvfbhotplugpoll=5)
#   nvtest-oc.sh --reserve on|off   TEST config only: fence physical 0x101300000-0x101340000 (every pmap_recycle_page
#                                   panic here named it; it is where the firmware loads systemd-boot, linked at that
#                                   base) with the driver tools/nvwindow/efi/build/NVWindowReserve.efi (Drivers/ +
#                                   UEFI>Drivers entry). A UEFI>ReservedMemory entry cannot do it (Not Found: systemd-
#                                   boot still occupies the pages); "on" removes such an entry. Check with
#                                   tools/nvwindow/check.sh after the restart. --refresh keeps the driver file.
#   nvtest-oc.sh --kext B on|off    TEST config only: set Enabled of the Kernel>Add entry whose BundlePath is B (e.g.
#                                   VoodooHDA.kext off). The kext files stay in Kexts/; --refresh keeps the setting.
#   nvtest-oc.sh --remove           delete EFI/OC-NVTEST and the loader entry
# A copy of the test config is kept in boot/nvtest/config.plist after every change.
set -eu
ESP_UUID=03F63831-530C-4C9A-9631-06B9F0CD0EA2
PROJ=$HOME/NvidiaTuringDriver
TESTDIR=OC-NVTEST
WR_DRV=NVWindowReserve.efi   # test-only OpenCore driver from tools/nvwindow/efi (see --reserve)
ENTRY=nvtest.conf
MARK=nvtest=1
mode=${1:-}
arg=${2:-}
arg2=${3:-}
case "$mode" in --where|--show|--deploy|--refresh|--stage|--arg|--reserve|--kext|--remove) ;;
  *) sed -n '2,29p' "$0"; exit 2 ;; esac

if [ "$mode" = --where ]; then
  if sysctl -n kern.bootargs | tr ' ' '\n' | grep -qx "$MARK"; then
    echo "TEST starter (kern.bootargs has $MARK)"
  else
    echo "EVERYDAY starter (no $MARK in kern.bootargs)"
  fi
  exit 0
fi

mounted_here=0
mp=$(diskutil info "$ESP_UUID" | awk -F': *' '/Mount Point/{print $2}')
if [ -z "$mp" ]; then
  sudo diskutil mount "$ESP_UUID" >/dev/null; mounted_here=1
  mp=$(diskutil info "$ESP_UUID" | awk -F': *' '/Mount Point/{print $2}')
fi
cleanup() {   # never leave the EFI partition mounted (a hard reset damaged OC-NVTEST once); retry while busy
  [ $mounted_here = 1 ] || return 0
  sync
  for _ in 1 2 3 4 5 6; do sudo diskutil unmount "$ESP_UUID" >/dev/null 2>&1 && return 0; sleep 2; done
  echo "WARNING: the EFI partition is STILL MOUNTED; unmount it: sudo diskutil unmount $ESP_UUID" >&2
}
trap cleanup EXIT
SRC="$mp/EFI/OC"; DST="$mp/EFI/$TESTDIR"; LE="$mp/loader/entries/$ENTRY"
[ -f "$SRC/config.plist" ] || { echo "no $SRC/config.plist"; exit 1; }
everyday_sum() { shasum -a 256 "$SRC/config.plist" "$mp/loader/loader.conf" "$mp/loader/entries/opencore.conf" | awk '{print $1}'; }
before=$(everyday_sum)

copy_tree() {   # everything of EFI/OC except config files; FAT writes leave ._ stubs, remove them
  sudo mkdir -p "$DST"
  COPYFILE_DISABLE=1 sudo rsync -rt --delete --exclude 'config*.plist*' --exclude '._*' --exclude "$WR_DRV" "$SRC/" "$DST/"
  sudo find "$DST" -name '._*' -type f -delete
  # the copy must be identical apart from the config files and the test-only window driver
  diff -rq -x 'config*.plist*' -x '._*' -x "$WR_DRV" "$SRC" "$DST" && echo "files identical to EFI/OC (config and $WR_DRV excluded)"
}
keep_copy() { mkdir -p "$PROJ/boot/nvtest"; cp "$DST/config.plist" "$PROJ/boot/nvtest/config.plist"; }

edit_config() {   # $1 = source plist, $2 = action (deploy | stage:<x> | show)
  TMP=$(mktemp)
  python3 -I - "$1" "$TMP" "$2" "$SRC/config.plist" <<'EOF'
import plistlib, sys
src, dst, action, everyday = sys.argv[1:5]
c = plistlib.load(open(src, 'rb'))
nv = c['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82']
args = nv['boot-args'].split()
def summary(tag, c):
    nv = c['NVRAM']['Add']['7C436110-AB2A-4BBB-A880-FE41995C9F82']
    print(tag, 'boot-args:', nv['boot-args'])
    print(tag, 'csr-active-config:', bytes(nv.get('csr-active-config', b'')).hex(),
          '| AMFIPass:', any(k['BundlePath'] == 'AMFIPass.kext' and k['Enabled'] for k in c['Kernel']['Add']),
          '| picker colour:', c['Misc']['Boot']['ConsoleAttributes'],
          '| instance:', repr(c['Misc']['Boot'].get('InstanceIdentifier', '')),
          '| WriteFlash:', c['NVRAM']['WriteFlash'], '| AllowSetDefault:', c['Misc']['Security']['AllowSetDefault'])
    rs = [r for r in c.get('UEFI', {}).get('ReservedMemory', []) if r.get('Enabled')]
    print(tag, 'reserved memory:', ', '.join('0x%x+0x%x %s' % (r['Address'], r['Size'], r.get('Type', 'Reserved')) for r in rs) or 'none',
          '| drivers:', ', '.join(d['Path'] for d in c.get('UEFI', {}).get('Drivers', []) if d.get('Enabled')))
    print(tag, 'kexts off:', ', '.join(k['BundlePath'] for k in c['Kernel']['Add'] if not k.get('Enabled')) or 'none')
WIN_ADDR, WIN_SIZE = 0x101300000, 0x40000
WR_DRV = 'NVWindowReserve.efi'
WR_NOTE = 'P15 test starter: fence phys 0x101300000-0x101340000 (systemd-boot image, panic window) as Reserved (nvtest-oc.sh --reserve)'
if action == 'show':
    summary('test:    ', c)
    summary('everyday:', plistlib.load(open(everyday, 'rb')))
    a = [x for x in args if x.startswith(('nvaccel', '-nvaccel'))]
    print('stage:', {(): 'off', ('nvaccel=1', '-nvaccelnoheadless'): '1', ('nvaccel=1',): '2'}.get(tuple(a), a))
    sys.exit(0)
if action == 'deploy':
    need = ['amfi_get_out_of_my_way=0x1', 'nvfb=1', 'nvprobe=0']
    ok = (bytes(nv.get('csr-active-config', b'')).hex() == '430a0000'
          and all(a in args for a in need)
          and any(k['BundlePath'] == 'AMFIPass.kext' and k['Enabled'] for k in c['Kernel']['Add']))
    if not ok:
        sys.exit('the source config does not carry the nullmoth settings (csr 430a0000, AMFIPass, amfi/nv args); '
                 'this script does not add them. Use boot/nvtest/config.plist or a config.p15-* backup as source.')
    c['Misc']['Boot']['ConsoleAttributes'] = 31
    c['Misc']['Boot']['InstanceIdentifier'] = 'NVTEST'
    c['Misc']['Security']['AllowSetDefault'] = False
    c['NVRAM']['WriteFlash'] = False
    if 'nvtest=1' not in args:
        args.append('nvtest=1')
elif action.startswith('arg:'):
    if 'nvtest=1' not in args:
        sys.exit('this is not the test config (no nvtest=1)')
    op = action[4:]
    if len(op) < 2 or op[0] not in '+-' or ' ' in op or op[1:] in ('nvtest=1', '-nvoff'):
        sys.exit('use --arg +X or --arg -X with one boot-arg (not nvtest=1 or -nvoff)')
    x = op[1:]
    key = x.split('=')[0]
    args = [a for a in args if a.split('=')[0] != key]
    if op[0] == '+':
        args.append(x)
elif action.startswith('reserve:'):
    if 'nvtest=1' not in args:
        sys.exit('this is not the test config (no nvtest=1)')
    on = action[8:]
    if on not in ('on', 'off'):
        sys.exit('use --reserve on or --reserve off')
    rm = c.setdefault('UEFI', {}).setdefault('ReservedMemory', [])
    rm[:] = [r for r in rm if not (r.get('Address') == WIN_ADDR and r.get('Size') == WIN_SIZE)]
    dr = c['UEFI'].setdefault('Drivers', [])
    dr[:] = [x for x in dr if x.get('Path') != WR_DRV]
    if on == 'on':
        dr.append({'Arguments': '', 'Comment': WR_NOTE, 'Enabled': True, 'HideVerbose': False, 'LoadEarly': False, 'Path': WR_DRV})
elif action.startswith('kext:'):
    if 'nvtest=1' not in args:
        sys.exit('this is not the test config (no nvtest=1)')
    bp, _, on = action[5:].rpartition(':')
    if on not in ('on', 'off') or not bp:
        sys.exit('use --kext <BundlePath> on|off')
    hits = [k for k in c['Kernel']['Add'] if k.get('BundlePath') == bp]
    if len(hits) != 1:
        sys.exit('%d Kernel>Add entries have BundlePath %r (need exactly 1)' % (len(hits), bp))
    print('kext %s: Enabled %s -> %s' % (bp, hits[0]['Enabled'], on == 'on'))
    hits[0]['Enabled'] = (on == 'on')
elif action.startswith('stage:'):
    if 'nvtest=1' not in args:
        sys.exit('this is not the test config (no nvtest=1)')
    args = [a for a in args if a not in ('nvaccel=1', '-nvaccelnoheadless')]
    st = action[6:]
    if st == '1':
        args += ['nvaccel=1', '-nvaccelnoheadless']
    elif st == '2':
        args += ['nvaccel=1']
    elif st != 'off':
        sys.exit('stage must be off, 1 or 2')
nv['boot-args'] = ' '.join(args)
summary('new test:', c)
plistlib.dump(c, open(dst, 'wb'), sort_keys=False)
EOF
}

case "$mode" in
  --show)
    [ -f "$DST/config.plist" ] || { echo "no test starter yet ($DST); run --deploy"; exit 1; }
    edit_config "$DST/config.plist" show; rm -f "$TMP"
    echo "loader entry:"; cat "$LE" 2>/dev/null || echo "  (missing: $LE)"
    echo "systemd-boot default:"; grep -E '^default' "$mp/loader/loader.conf" ;;
  --deploy)
    [ -e "$DST" ] && { echo "$DST exists already; use --refresh, --stage or --remove"; exit 1; }
    edit_config "$SRC/config.plist" deploy
    plutil -lint "$TMP" >/dev/null
    copy_tree
    sudo cp "$TMP" "$DST/config.plist"; rm -f "$TMP"
    printf 'title   macOS NVIDIA TEST (OpenCore)\nefi     /EFI/%s/OpenCore.efi\nsort-key 1-nvtest\n' "$TESTDIR" > "$TMP.le"
    sudo cp "$TMP.le" "$LE"; rm -f "$TMP.le"
    sudo find "$mp/loader/entries" "$DST" -name '._*' -type f -delete
    keep_copy
    echo "deployed: $DST + $LE" ;;
  --refresh)
    [ -f "$DST/config.plist" ] || { echo "no test starter yet; run --deploy"; exit 1; }
    copy_tree ;;
  --stage)
    [ -f "$DST/config.plist" ] || { echo "no test starter yet; run --deploy"; exit 1; }
    edit_config "$DST/config.plist" "stage:$arg"
    plutil -lint "$TMP" >/dev/null
    sudo cp "$TMP" "$DST/config.plist"; rm -f "$TMP"
    sudo find "$DST" -maxdepth 1 -name '._*' -type f -delete
    keep_copy
    echo "test config set to stage $arg; it applies on the next boot through the TEST starter" ;;
  --arg)
    [ -f "$DST/config.plist" ] || { echo "no test starter yet; run --deploy"; exit 1; }
    edit_config "$DST/config.plist" "arg:$arg"
    plutil -lint "$TMP" >/dev/null
    sudo cp "$TMP" "$DST/config.plist"; rm -f "$TMP"
    sudo find "$DST" -maxdepth 1 -name '._*' -type f -delete
    keep_copy
    echo "test config: $arg; it applies on the next boot through the TEST starter" ;;
  --reserve)
    [ -f "$DST/config.plist" ] || { echo "no test starter yet; run --deploy"; exit 1; }
    WR_SRC="$PROJ/tools/nvwindow/efi/build/$WR_DRV"
    if [ "$arg" = on ]; then
      [ -f "$WR_SRC" ] || { echo "build the driver first: tools/nvwindow/efi/build.sh test"; exit 1; }
      head -c 2 "$WR_SRC" | grep -q MZ || { echo "$WR_SRC is not a PE image"; exit 1; }
    fi
    cp "$DST/config.plist" "$PROJ/build/config.nvtest-before-reserve-$(date +%Y%m%d-%H%M%S).plist"
    edit_config "$DST/config.plist" "reserve:$arg"
    plutil -lint "$TMP" >/dev/null
    if [ "$arg" = on ]; then
      sudo cp "$WR_SRC" "$DST/Drivers/$WR_DRV"; cmp "$WR_SRC" "$DST/Drivers/$WR_DRV" && echo "driver copied: Drivers/$WR_DRV"
    else
      sudo rm -f "$DST/Drivers/$WR_DRV"
    fi
    sudo cp "$TMP" "$DST/config.plist"; rm -f "$TMP"
    sudo find "$DST" -maxdepth 2 -name '._*' -type f -delete
    keep_copy
    echo "test config: window reservation $arg; it applies on the next boot through the TEST starter" ;;
  --kext)
    [ -f "$DST/config.plist" ] || { echo "no test starter yet; run --deploy"; exit 1; }
    [ -n "$arg" ] && [ -n "$arg2" ] || { echo "use --kext <BundlePath> on|off"; exit 2; }
    [ -d "$DST/Kexts/$arg" ] || { echo "no $DST/Kexts/$arg"; exit 1; }
    cp "$DST/config.plist" "$PROJ/build/config.nvtest-before-kext-$(date +%Y%m%d-%H%M%S).plist"
    edit_config "$DST/config.plist" "kext:$arg:$arg2"
    plutil -lint "$TMP" >/dev/null
    sudo cp "$TMP" "$DST/config.plist"; rm -f "$TMP"
    sudo find "$DST" -maxdepth 1 -name '._*' -type f -delete
    keep_copy
    echo "test config: kext $arg $arg2; it applies on the next boot through the TEST starter" ;;
  --remove)
    sudo rm -rf "$DST"; sudo rm -f "$LE"
    echo "removed $DST and $LE" ;;
esac

after=$(everyday_sum)
if [ "$before" = "$after" ]; then echo "everyday config, loader.conf and opencore.conf: unchanged"
else echo "WARNING: an everyday boot file changed during this run"; exit 1; fi
