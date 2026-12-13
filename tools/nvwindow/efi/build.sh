#!/bin/bash
# Build NVWindowReserve.efi (OpenCore driver, see NVWindowReserve.c) with Xcode's clang + link.py.
#   build.sh          build build/NVWindowReserve.efi
#   build.sh test     also run the host test against a fake firmware (needs a systemd-bootx64.efi copy:
#                     SDBOOT=/path/to/systemd-bootx64.efi, default: the scratch copy taken from the ESP)
set -eu
cd "$(dirname "$0")"
mkdir -p build
xcrun clang -target x86_64-unknown-windows -ffreestanding -fno-builtin -fno-stack-protector -mno-red-zone -fshort-wchar \
  -fno-asynchronous-unwind-tables -fno-unwind-tables -fno-exceptions -Os -Wall -Wextra -Werror \
  -c NVWindowReserve.c -o build/NVWindowReserve.obj
python3 -I link.py build/NVWindowReserve.obj build/NVWindowReserve.efi efi_main 11
shasum -a 256 build/NVWindowReserve.efi
if [ "${1:-}" = test ]; then
  xcrun clang -O1 -Wall -Wextra -Werror -Wno-unused-function -o build/test test.c
  ./build/test "${SDBOOT:-build/systemd-bootx64.efi}"
fi
