#!/bin/bash
# Disassemble [start,end) of a kernel collection (fileset KCs here have vmaddr == file offset) with addresses,
# rip-relative targets and cstrings resolved. Usage: dis.sh START END [KC]
# (llvm-objdump will not disassemble inside the KC directly: dd the bytes, wrap them with .incbin, annotate.)
set -eu
KC=${3:-/System/Library/KernelCollections/SystemKernelExtensions.kc}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
a=$(($1)); b=$(($2))
dd if="$KC" of="$T/c.bin" bs=1 skip=$a count=$((b-a)) 2>/dev/null
printf '.text\n.incbin "%s"\n' "$T/c.bin" > "$T/c.s"; clang -c -arch x86_64 "$T/c.s" -o "$T/c.o"
"$(xcrun -f llvm-objdump)" -d --no-show-raw-insn --x86-asm-syntax=intel "$T/c.o" | tail -n +7 > "$T/c.txt"
python3 -I "$(dirname "$0")/ann.py" "$T/c.txt" "$(printf '%#x' $a)" "$KC"
