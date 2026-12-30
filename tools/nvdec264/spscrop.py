#!/usr/bin/env python3
"""Rewrite the frame cropping of the SPS in an AVCC1 stream file (vtharness.m's format), for crop tests of the
H.264 decoders: the slices stay as they are, only the visible window changes.

usage: spscrop.py IN.avcc OUT.avcc LEFT RIGHT TOP BOTTOM   (offsets in the SPS's units: 2 pixels / 2 rows for 4:2:0
frames). Refuses SPSs with scaling matrices (not needed for the test streams).
"""
import struct
import sys


class Bits:
    def __init__(self, data):
        self.d, self.p = data, 0

    def u(self, n):
        v = 0
        for _ in range(n):
            v = (v << 1) | ((self.d[self.p >> 3] >> (7 - (self.p & 7))) & 1)
            self.p += 1
        return v

    def ue(self):
        z = 0
        while self.u(1) == 0:
            z += 1
        return (1 << z) - 1 + self.u(z)

    def se(self):
        k = self.ue()
        return (k + 1) // 2 if k & 1 else -(k // 2)


def unescape(nal):
    out, zeros = bytearray(), 0
    for b in nal:
        if zeros >= 2 and b == 3:
            zeros = 0
            continue
        out.append(b)
        zeros = zeros + 1 if b == 0 else 0
    return bytes(out)


def escape(rbsp):
    out, zeros = bytearray(), 0
    for b in rbsp:
        if zeros >= 2 and b <= 3:
            out.append(3)
            zeros = 0
        out.append(b)
        zeros = zeros + 1 if b == 0 else 0
    return bytes(out)


def bits_of(data, start, end):
    return [(data[i >> 3] >> (7 - (i & 7))) & 1 for i in range(start, end)]


def ue_bits(v):
    v += 1
    n = v.bit_length()
    return [0] * (n - 1) + [(v >> (n - 1 - i)) & 1 for i in range(n)]


def recrop(sps_nal, crop):
    rbsp = unescape(sps_nal[1:])
    b = Bits(rbsp)
    profile = b.u(8); b.u(16); b.ue()
    if profile in (100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135):
        cf = b.ue()
        if cf == 3:
            b.u(1)
        b.ue(); b.ue(); b.u(1)
        if b.u(1):
            raise SystemExit("SPS has scaling matrices: not supported here")
    b.ue()
    poc = b.ue()
    if poc == 0:
        b.ue()
    elif poc == 1:
        b.u(1); b.se(); b.se()
        for _ in range(b.ue()):
            b.se()
    b.ue(); b.u(1); b.ue(); b.ue()
    if b.u(1) == 0:
        b.u(1)
    b.u(1)
    head_end = b.p                       # frame_cropping_flag starts here
    if b.u(1):
        old = [b.ue() for _ in range(4)]
    else:
        old = None
    tail_start = b.p
    total = len(rbsp) * 8
    while total > 0 and not (rbsp[(total - 1) >> 3] >> (7 - ((total - 1) & 7))) & 1:
        total -= 1                       # drop the alignment zeros
    total -= 1                           # and the stop bit
    bits = bits_of(rbsp, 0, head_end) + [1] + sum((ue_bits(v) for v in crop), []) + bits_of(rbsp, tail_start, total) + [1]
    bits += [0] * (-len(bits) % 8)
    out = bytes(int("".join(map(str, bits[i:i + 8])), 2) for i in range(0, len(bits), 8))
    return bytes([sps_nal[0]]) + escape(out), old


def main(src, dst, *crop):
    crop = [int(c) for c in crop]
    d = open(src, "rb").read()
    if d[:8] != b"AVCC1\0\0\0":
        raise SystemExit(f"{src}: not an AVCC1 file")
    nal_len, n = struct.unpack_from("<II", d, 8)
    p, ps = 16, []
    for _ in range(n):
        (l,) = struct.unpack_from("<I", d, p)
        ps.append(d[p + 4:p + 4 + l])
        p += 4 + l
    out = bytearray(d[:16])
    for s in ps:
        if s[0] & 0x1F == 7:
            s, old = recrop(s, crop)
            print(f"SPS crop {old} -> {crop}")
        out += struct.pack("<I", len(s)) + s
    out += d[p:]
    open(dst, "wb").write(out)


if __name__ == "__main__":
    if len(sys.argv) != 7:
        raise SystemExit(__doc__)
    main(*sys.argv[1:])
