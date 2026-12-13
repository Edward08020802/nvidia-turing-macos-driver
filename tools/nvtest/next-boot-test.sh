#!/bin/bash
# Make the NEXT restart go to the NVIDIA test starter once, without touching the boot menu's default:
# sets systemd-boot's one-shot variable LoaderEntryOneShot = "nvtest.conf" (systemd-boot deletes it when it uses it).
# It does not restart the Mac; do that yourself afterwards.
# UNTESTED as of 2026-11-12. If the Mac still starts the everyday OpenCore (black picker): restart, and at the
# 3-second boot menu press Down to "macOS NVIDIA TEST (OpenCore)", then Enter.
#   next-boot-test.sh           set it
#   next-boot-test.sh --clear   remove it again
set -eu
G=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
if [ "${1:-}" = --clear ]; then
  sudo nvram -d "$G:LoaderEntryOneShot" || true
  echo "cleared"; exit 0
fi
v="$(printf 'nvtest.conf' | sed 's/./&%00/g')%00%00"     # UTF-16LE + terminator, as systemd-boot stores it
sudo nvram "$G:LoaderEntryOneShot=$v"
nvram "$G:LoaderEntryOneShot"
echo "next restart -> test starter (blue OpenCore picker). After login check: tools/nvtest/nvtest-oc.sh --where"
