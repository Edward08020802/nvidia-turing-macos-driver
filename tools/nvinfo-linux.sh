#!/bin/sh
# Collects what the macOS NVIDIA driver work needs from the P15's dGPU, under Linux (run as root: sudo sh nvinfo-linux.sh).
# Writes next to itself into nvinfo/ (put this on the ESP so macOS can read the result):
#   lspci.txt      lspci -nnvvvk of every NVIDIA function + the PCIe port above it, plus power state / runtime PM
#   acpi/          raw DSDT + SSDTs (the dGPU's _ON/_OFF/_PS0/_PS3/_PR3/_DSM power methods live here)
#   vbios.rom      the GPU's VBIOS (devinit scripts, DCB, memory timings) via the PCI ROM BAR, if readable
#   vbios-nouveau.rom  nouveau's full VBIOS shadow incl. the 0xE0 expansion image with FWSEC (debugfs)
#   dmesg.txt      nouveau/nvidia kernel messages; modules.txt  loaded GPU drivers; firmware.txt  nvidia firmware files
# Read-only: it changes nothing on the GPU except briefly enabling the PCI ROM BAR read (standard sysfs 'rom' interface).
set -u
out="$(dirname "$0")/nvinfo"; mkdir -p "$out/acpi"
lspci -nn | grep -i '10de:' > "$out/lspci.txt"
for d in $(lspci -D -d 10de: | cut -d' ' -f1); do
  echo "===== $d" >> "$out/lspci.txt"; lspci -nnvvvk -s "$d" >> "$out/lspci.txt" 2>&1
  p=$(basename "$(dirname "$(readlink -f /sys/bus/pci/devices/$d)")")
  echo "== parent port $p" >> "$out/lspci.txt"; lspci -nnvvv -s "$p" >> "$out/lspci.txt" 2>&1
  for f in power_state power/runtime_status power/control d3cold_allowed current_link_speed current_link_width; do
    [ -e "/sys/bus/pci/devices/$d/$f" ] && echo "$f: $(cat /sys/bus/pci/devices/$d/$f)" >> "$out/lspci.txt"
  done
  [ -e "/sys/bus/pci/devices/$d/firmware_node/path" ] && echo "acpi path: $(cat /sys/bus/pci/devices/$d/firmware_node/path)" >> "$out/lspci.txt"
done
cp /sys/firmware/acpi/tables/DSDT "$out/acpi/DSDT.aml" 2>/dev/null
for t in /sys/firmware/acpi/tables/SSDT*; do cp "$t" "$out/acpi/$(basename "$t").aml"; done 2>/dev/null
vga=$(lspci -D -d 10de: | awk '/VGA|3D/{print $1; exit}')
if [ -n "$vga" ] && [ -e "/sys/bus/pci/devices/$vga/rom" ]; then
  echo 1 > "/sys/bus/pci/devices/$vga/rom"; cat "/sys/bus/pci/devices/$vga/rom" > "$out/vbios.rom" 2>/dev/null; echo 0 > "/sys/bus/pci/devices/$vga/rom"
fi
# nouveau's full VBIOS shadow (read from PROM): unlike the PCI ROM above it includes the NVIDIA expansion image
# (PCI code type 0xE0) that holds the falcon ucode table / FWSEC. Needs debugfs (mounted by default on Arch).
mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug 2>/dev/null
for f in /sys/kernel/debug/dri/*/vbios.rom; do [ -s "$f" ] && cp "$f" "$out/vbios-nouveau.rom" && break; done 2>/dev/null
dmesg | grep -iE 'nouveau|nvidia|nvrm|10de' > "$out/dmesg.txt" 2>&1
lsmod | grep -iE 'nouveau|nvidia' > "$out/modules.txt"
ls -laR /lib/firmware/nvidia 2>/dev/null | head -200 > "$out/firmware.txt"
ls -la "$out" "$out/acpi"; echo "done -> $out"
