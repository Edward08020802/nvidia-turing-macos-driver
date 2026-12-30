#!/usr/bin/env python3
"""Make a faster libnvdec_h264_t2d.dylib (nullmoth 3.2's H.264 NVDEC decoder for GPUs before Blackwell).

usage: make_t2d_fast.py [--no-wait] [--no-direct] <installed libnvdec_h264_t2d.dylib> <objdir> <out dylib>
       objdir holds fastpath.o, waitloop.o and emitpatch.o (build.sh makes them).
       --no-wait, --no-direct leave out change 2 / change 3 (for A/B tests).

Three changes, all CPU-side; what the library asks NVDEC to do is unchanged (2026-12-18, tools/nvdec264/README.md):
  1. nvd264_detile (0x80c0, 720 bytes; exported) becomes fastpath.c's code: nvd264_detile_fast in its place, then
     the shared untile loop and emit_untile. Same untiling of the classic block-linear layout, in 16-byte runs
     instead of one byte at a time.
  2. decode_pending's busy-wait for the NVDEC completion semaphore (0x7794..0x77f2) becomes waitloop.s, in place:
     a poll every 50 us, asleep in between, as libnvdec_hevc.dylib does; the code after it is unchanged.
  3. emit_picture (emitpatch.s) skips its staging copy (0x15c1 -> 0x1647) and, where it memcpy'd the staging rows into
     the pixel buffer (0x1718..0x17d0), calls emit_untile to untile the visible picture straight into it.

Refuses any input but the library the offsets were read from (SHA-256 below), unexpected bytes at any patch site, any
relocation but a pc-relative branch to a known place, and pieces that do not fit. Sign the output ad hoc after.
"""
import hashlib
import struct
import sys

KNOWN_SHA256 = "fdfd6e9c356bb4eac42d6841d950db3545cb97e6bcb2b039132d190119a52de3"   # nullmoth 3.2, mode 0 (make_nvdec_t2d.py)

# (object, first symbol, symbol after the piece or None = end of section, address, bytes the piece may use,
#  original bytes expected at the address, change number). The whole region is replaced (unused rest = int3).
PIECES = [
    ("fastpath.o", "_nvd264_detile_fast", None, 0x80C0, 0x8390 - 0x80C0, "554889e54157", 1),
    ("waitloop.o", "_waitloop", None, 0x7794, 0x77F2 - 0x7794, "418b064439f87956", 2),
    ("emitpatch.o", "_emit_skip", "_emit_call", 0x15C1, 0x1647 - 0x15C1, "486345a848635dac", 3),
    ("emitpatch.o", "_emit_call", None, 0x1718, 0x17D0 - 0x1718, "4963c7488945984c", 3),
]
# places in the library the snippets jump to, with the bytes expected there
EXTERNAL = {"_at_1647": (0x1647, "48c745d000000000"), "_at_17d0": (0x17D0, "488b7dd031f6e897")}
CHECKS = [(0x1642, "e8796a0000"), (0x77F0, "77a2")]   # emit_picture's call of nvd264_detile; the old loop's ja back


def parse_object(path):
    """(__text bytes, [(r_address, symbolnum, pcrel, length, extern, type)], [(name, value, defined)]) of an x86_64 .o"""
    d = open(path, "rb").read()
    magic, cputype, _, filetype, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", d, 0)
    if magic != 0xFEEDFACF or cputype != 0x01000007 or filetype != 1:
        raise SystemExit(f"{path}: not an x86_64 object file")
    off, text, syms = 32, None, []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", d, off)
        if cmd == 0x19:                                           # LC_SEGMENT_64
            nsects = struct.unpack_from("<I", d, off + 64)[0]
            for i in range(nsects):
                s = off + 72 + i * 80
                sect, seg = d[s:s + 16].rstrip(b"\0"), d[s + 16:s + 32].rstrip(b"\0")
                addr, ssize, soff, _, reloff, nreloc = struct.unpack_from("<QQIIII", d, s + 32)
                if (seg, sect) == (b"__TEXT", b"__text"):
                    relocs = []
                    for r in range(nreloc):
                        ra, info = struct.unpack_from("<iI", d, reloff + 8 * r)
                        relocs.append((ra, info & 0xFFFFFF, (info >> 24) & 1, (info >> 25) & 3, (info >> 27) & 1, info >> 28))
                    text = (d[soff:soff + ssize], relocs, addr, i + 1)
        elif cmd == 0x2:                                          # LC_SYMTAB
            symoff, nsyms, stroff, _ = struct.unpack_from("<IIII", d, off + 8)
            for i in range(nsyms):
                strx, ntype, nsect, _, value = struct.unpack_from("<IBBHQ", d, symoff + 16 * i)
                name = d[stroff + strx:d.index(b"\0", stroff + strx)].decode()
                syms.append((name, value, (ntype & 0x0E) == 0x0E))      # N_SECT = defined here
        off += size
    if text is None:
        raise SystemExit(f"{path}: no __TEXT,__text")
    code, relocs, base, _ = text
    return code, relocs, [(n, v - base if defd else None, defd) for n, v, defd in syms]


def main(src, objdir, dst, skip):
    data = bytearray(open(src, "rb").read())
    if hashlib.sha256(data).hexdigest() != KNOWN_SHA256:
        raise SystemExit(f"{src} is not the known decoder ({KNOWN_SHA256[:8]}...): read the offsets again before patching")
    for addr, hexbytes in CHECKS + [(a, h) for _, _, _, a, _, h, _ in PIECES] + list(EXTERNAL.values()):
        want = bytes.fromhex(hexbytes)
        if data[addr:addr + len(want)] != want:
            raise SystemExit(f"unexpected bytes at {addr:#x}: {data[addr:addr + len(want)].hex()} (want {hexbytes})")
    pieces = [p for p in PIECES if p[6] not in skip]
    objs = {name: parse_object(f"{objdir}/{name}") for name in sorted({p[0] for p in pieces})}

    # where every placed symbol ends up
    where = {n: a for n, (a, _) in EXTERNAL.items()}
    spans = []                                                    # (object, start, end, address)
    for obj, first, after, addr, room, _, _ in pieces:
        code, _, syms = objs[obj]
        defined = {n: v for n, v, dfd in syms if dfd}
        start = defined[first]
        end = defined[after] if after else len(code)
        if obj == "fastpath.o" and start != 0:
            raise SystemExit("fastpath.o: _nvd264_detile_fast must be its first function")
        if end - start > room:
            raise SystemExit(f"{obj}:{first}: {end - start} bytes do not fit in {room} at {addr:#x}")
        spans.append((obj, start, end, addr))
        for n, v in defined.items():
            if start <= v < end:
                where[n] = addr + v - start

    for obj, start, end, addr in spans:
        code, relocs, syms = objs[obj]
        piece = bytearray(code[start:end])
        for ra, symnum, pcrel, length, extern, rtype in relocs:
            if not start <= ra < end:
                continue
            if rtype not in (1, 2) or not pcrel or length != 2 or not extern:
                raise SystemExit(f"{obj}: relocation at {ra:#x} is not a pc-relative 32-bit branch to a symbol")
            name = syms[symnum][0]
            if name not in where:
                raise SystemExit(f"{obj}: branch at {ra:#x} to {name}, which is not placed")
            p = addr + ra - start
            addend = struct.unpack_from("<i", piece, ra - start)[0]
            struct.pack_into("<i", piece, ra - start, where[name] + addend - (p + 4))
        room = next(r for o, f, _, a, r, _, _ in pieces if a == addr)
        data[addr:addr + room] = bytes(piece) + b"\xcc" * (room - len(piece))

    # every relocation of a placed object must have been inside a placed piece
    for obj, (code, relocs, syms) in objs.items():
        for ra, *_ in relocs:
            if not any(o == obj and s <= ra < e for o, s, e, _ in spans):
                raise SystemExit(f"{obj}: relocation at {ra:#x} lies outside the placed pieces")

    with open(dst, "wb") as f:
        f.write(data)
    done = {1: "nvd264_detile -> 16-byte runs", 2: "completion wait -> 50 us sleeps", 3: "emit_picture untiles into the pixel buffer"}
    print(f"wrote {dst}: " + "; ".join(v for k, v in done.items() if k not in skip) +
          f" (code {len(objs['fastpath.o'][0])} of {0x8390 - 0x80C0} bytes; emit_untile at {where.get('_emit_untile', 0):#x})")


if __name__ == "__main__":
    args = sys.argv[1:]
    skip = {2} if "--no-wait" in args else set()
    skip |= {3} if "--no-direct" in args else set()
    args = [a for a in args if a not in ("--no-wait", "--no-direct")]
    if len(args) != 3:
        raise SystemExit(__doc__)
    main(*args, skip=skip)
