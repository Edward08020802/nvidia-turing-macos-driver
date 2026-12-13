#!/usr/bin/env python3
"""List the PCI ROM images, the BIT tokens and the falcon ucode table (FWSEC) of an NVIDIA VBIOS dump.

Structures: open-gpu-kernel-modules 570.144 src/nvidia/src/kernel/gpu/gsp/kernel_gsp_fwsec.c (BIT_HEADER_V1_00,
BIT_TOKEN_V1_00, BIT_TOKEN_FALCON_DATA 0x70, FALCON_UCODE_TABLE_HDR_V1, FALCON_UCODE_TABLE_ENTRY_V1, FALCON_UCODE_DESC_V2/V3).
Falcon table and descriptor pointers past the end of image 0 point into the first 0xE0 expansion image
(nouveau nvbios_addr(): addr - image0_size + imaged_addr; RM: expansionRomOffset + ptr).
Usage: tools/vbios.py p15/vbios.rom [--extract OUTDIR]
"""
import struct, sys, os

APPIDS = {0x05: "FIRMWARE_SEC_LIC", 0x45: "FWSEC_DBG", 0x85: "FWSEC_PROD"}


def images(rom):
    # Like nouveau nvbios_imagen(): images start with 0xAA55, 0xBB77 or "NV" (0x4E56, NVIDIA's own images such as the
    # 0xE0 expansion image), and an NPDE record right after the PCIR overrides the image size and the last-image flag.
    off, out = 0, []
    while off + 0x1a <= len(rom) and struct.unpack_from("<H", rom, off)[0] in (0xaa55, 0xbb77, 0x4e56):
        pcir = off + struct.unpack_from("<H", rom, off + 0x18)[0]
        if rom[pcir:pcir + 4] not in (b"PCIR", b"NPDS"):
            break
        vid, did = struct.unpack_from("<HH", rom, pcir + 4)
        length = struct.unpack_from("<H", rom, pcir + 0x10)[0] * 512
        code, last = rom[pcir + 0x14], rom[pcir + 0x15] & 0x80
        npde = (pcir + struct.unpack_from("<H", rom, pcir + 0x0a)[0] + 0xf) & ~0xf
        if rom[npde:npde + 4] == b"NPDE":
            length = struct.unpack_from("<H", rom, npde + 8)[0] * 512
            last = rom[npde + 0x0a] & 0x80
        out.append((off, length, code, vid, did))
        if last or not length:
            break
        off += length
    return out


def bit_tokens(rom):
    i = rom.find(b"\xff\xb8BIT\x00")
    if i < 0:
        return None, []
    _id, sig, ver, hsize, tsize, count, _ck = struct.unpack_from("<HIHBBBB", rom, i)
    toks = []
    for t in range(count):
        p = i + hsize + t * tsize
        tid, dver, dsize = struct.unpack_from("<BBH", rom, p)
        dptr = struct.unpack_from("<I" if tsize >= 8 else "<H", rom, p + 4)[0]
        toks.append((tid, dver, dsize, dptr))
    return i, toks


def main():
    rom = open(sys.argv[1], "rb").read()
    outdir = sys.argv[sys.argv.index("--extract") + 1] if "--extract" in sys.argv else None
    print("ROM %s: %d bytes" % (sys.argv[1], len(rom)))
    imgs = images(rom)
    for off, length, code, vid, did in imgs:
        print("  image @0x%05x len 0x%05x code type 0x%02x  %04x:%04x" % (off, length, code, vid, did))
    ext = next((o for o, l, c, v, d in imgs if c == 0xE0), None)
    if ext is not None:
        ext -= imgs[0][1]   # expansionRomOffset: pointers count image 0 first
    bit, toks = bit_tokens(rom)
    print("BIT header @0x%x, %d tokens" % (bit, len(toks)) if bit is not None else "no BIT header")
    for tid, dver, dsize, dptr in toks:
        print("  token '%s' 0x%02x v%d size %3d ptr 0x%05x" % (chr(tid) if 32 < tid < 127 else "?", tid, dver, dsize, dptr))
    falcon = [t for t in toks if t[0] == 0x70]
    if not falcon:
        sys.exit("no falcon data token (0x70)")
    tptr = struct.unpack_from("<I", rom, falcon[0][3])[0]
    if ext is None:
        sys.exit("falcon table ptr 0x%x, but the dump has no 0xE0 expansion image (dump is incomplete)" % tptr)
    base = ext + tptr
    ver, hsize, esize, count, dver, dsize = struct.unpack_from("<6B", rom, base)
    print("Falcon ucode table @0x%x (expansionRomOffset 0x%x + 0x%x): version %d, header %d, entry %d, %d entries,"
          " desc version %d size %d" % (base, ext, tptr, ver, hsize, esize, count, dver, dsize))
    for e in range(count):
        app, target, dptr = struct.unpack_from("<BBI", rom, base + hsize + e * esize)
        d = ext + dptr
        vdesc = struct.unpack_from("<I", rom, d)[0] if d + 4 <= len(rom) else 0
        dv, dsz = (vdesc >> 8) & 0xff, vdesc >> 16
        line = "  entry %2d app 0x%02x %-16s target 0x%02x desc @0x%05x v%d size %d" % (
            e, app, APPIDS.get(app, ""), target, d, dv, dsz)
        if app in APPIDS and dv == 3 and d + 44 <= len(rom):
            (_h, stored, pkc, iface, imem_pb, imem_sz, imem_vb, dmem_pb, dmem_sz, eng_mask, ucode_id, sig_cnt,
             sig_ver, _r) = struct.unpack_from("<9IHBBHH", rom, d)
            line += ("\n     V3: stored %d, PKC data @+%d, interface @+%d, IMEM %d bytes @0x%x (virt 0x%x), DMEM %d bytes"
                     " @0x%x, engine mask 0x%x, ucode id %d, %d signatures (versions 0x%x)" % (
                         stored, pkc, iface, imem_sz, imem_pb, imem_vb, dmem_sz, dmem_pb, eng_mask, ucode_id, sig_cnt,
                         sig_ver))
            img = d + dsz   # signatures follow the 44-byte desc, then the image
            if outdir:
                os.makedirs(outdir, exist_ok=True)
                name = os.path.join(outdir, "fwsec-%s-entry%d.bin" % (APPIDS[app].lower(), e))
                open(name, "wb").write(rom[d:d + dsz + stored])
                line += "\n     wrote %s (%d bytes: desc + signatures + image)" % (name, dsz + stored)
        elif app in APPIDS and dv == 2 and d + 60 <= len(rom):
            f = struct.unpack_from("<15I", rom, d)
            line += "\n     V2: stored %d, uncompressed %d, entry 0x%x, interface @0x%x, IMEM %d, DMEM @%d %d" % (
                f[1], f[2], f[3], f[4], f[6], f[10], f[12])
            if outdir:   # V2: the image (IMEM then DMEM, StoredSize bytes) follows the 60-byte descriptor
                os.makedirs(outdir, exist_ok=True)
                name = os.path.join(outdir, "fwsec-%s-entry%d.bin" % (APPIDS[app].lower(), e))
                open(name, "wb").write(rom[d:d + dsz + f[1]])
                line += "\n     wrote %s (%d bytes: desc + image)" % (name, dsz + f[1])
        print(line)


if __name__ == "__main__":
    main()
