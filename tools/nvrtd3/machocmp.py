#!/usr/bin/env python3
"""machocmp.py A B: md5 of each x86_64 Mach-O with its code signature taken out, so two builds of the same code compare
equal however much room codesign reserved for the signature (the 3.2 release NVRM was signed with a 16 KB smaller
reservation than a local `codesign -s -` gives, which changes __LINKEDIT's vmsize in the header page and so the cdhash).
Zeroed before hashing: __LINKEDIT vmsize/filesize, LC_CODE_SIGNATURE dataoff/datasize; the file is cut at dataoff.
Prints "<md5 A> <md5 B>" and exits 0 when they match."""
import hashlib, struct, sys

def norm(path):
    b = bytearray(open(path, 'rb').read())
    magic, cpu, sub, ftype, ncmds, sizeofcmds, flags, _ = struct.unpack_from('<IiiIIIII', b, 0)
    assert magic == 0xfeedfacf, path + ': not a 64-bit Mach-O'
    off, cut = 32, len(b)
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', b, off)
        if cmd == 0x19 and b[off + 8:off + 24].rstrip(b'\0') == b'__LINKEDIT':   # LC_SEGMENT_64: vmsize @+32, filesize @+48
            struct.pack_into('<Q', b, off + 32, 0); struct.pack_into('<Q', b, off + 48, 0)
        elif cmd == 0x1d:                                                        # LC_CODE_SIGNATURE
            dataoff, _ = struct.unpack_from('<II', b, off + 8); cut = dataoff
            struct.pack_into('<II', b, off + 8, 0, 0)
        off += size
    return hashlib.md5(bytes(b[:cut])).hexdigest()

a, c = norm(sys.argv[1]), norm(sys.argv[2])
print(a, c)
sys.exit(0 if a == c else 1)
