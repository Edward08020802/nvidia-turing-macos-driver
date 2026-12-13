#!/usr/bin/env python3
"""sass.py - assembler for NVIDIA Turing (sm_75) SASS, for the T2000 compute path (tools/nvgsp).

Instruction encodings are ported from Mesa NAK, ext/mesa/src/nouveau/compiler/nak/sm70_encode.rs (MIT, Collabora;
commit f7a95102), the Volta+ encoder NAK uses for sm_75. Automatic scheduling uses NAK's Turing latency classes
(sm75_instr_latencies.rs, MIT, Red Hat). Deviations from NAK are marked "nvcc:" and match encodings that ran on the
T2000 (HANDOFF.md 2026-11-08 16:15).

Usage (run with python3 -I):
  sass.py kernel.s                     listing: address, lo/hi words, control, source
  sass.py kernel.s -o kernel.bin       raw code (little-endian, 16 bytes per instruction)
  sass.py kernel.s -c NAME -o k.h      C array `static const uint64_t NAME[]` of lo/hi pairs
  sass.py --selftest                   check against the hardware-verified encodings

Source syntax (nvdisasm-like; one instruction per line, `;` optional, `//` or `#` comments):
  label:
  [B0-----:R-:W1:Y:S04] @!P0 IADD3 R0, P0, R1, c[0x0][0x160], RZ ;
  .raw 0x000000000000794d 0x000fea0003800000      // literal 128-bit instruction (lo, hi)

Control prefix `[Bwwwwww:Rr:Ww:Y:Snn]` (same layout as CuAssembler): B = scoreboards to wait on (digit i at
position i, '-' = no), R/W = read/write scoreboard this instruction sets ('-' = none), Y = yield bit 109 set
('-' = clear), S = stall cycles 0-15. If no line has a prefix, the assembler schedules everything itself (stalls,
scoreboards, yield) conservatively from NAK's Turing latency tables; a file that uses prefixes must give one on
every instruction. `.reuse` after a register sets its operand-reuse flag (only meaningful with explicit control).

Operands: R0-R254, RZ; UR0-UR62, URZ; P0-P6, PT; UP0-UP6, UPT; B0-B15 (convergence barriers); SR_TID.X etc.;
c[0x0][0x160], c[0x0][R2+0x10] (LDC); [R2.64+UR4+0x10], [R4.X4+0x20] (memory); immediates 0x10, -3, 1.5, +INF.
In float instructions a decimal immediate is a float value and a hex immediate is the raw bit pattern (for
DADD/DMUL/DFMA/DSETP: the high 32 bits of the double). Source modifiers: -R1, |R1|, -|R1|, ~R1, !P0.
Branch targets: a label, `.` (this instruction) or an absolute byte address.
"""

import argparse
import re
import struct
import sys

# --------------------------------------------------------------------------------------------------------------
# Operands


class AsmError(Exception):
    pass


class Reg:
    def __init__(self, file, idx, neg=False, abs_=False, bnot=False, reuse=False, is64=False, stride=0):
        self.file, self.idx, self.neg, self.abs, self.bnot = file, idx, neg, abs_, bnot
        self.reuse, self.is64, self.stride = reuse, is64, stride

    @property
    def zero(self):
        return self.idx == (255 if self.file == 'R' else 63)

    def __repr__(self):
        return f"{self.file}{'Z' if self.zero else self.idx}"


class Pred:
    def __init__(self, file, idx, neg=False):
        self.file, self.idx, self.neg = file, idx, neg   # idx 7 = PT/UPT

    def __repr__(self):
        return f"{'!' if self.neg else ''}{self.file}{'T' if self.idx == 7 else self.idx}"


class Imm:
    def __init__(self, text, is_float, value):
        self.text, self.is_float, self.value = text, is_float, value   # value: int or float


class CBuf:
    def __init__(self, idx, off, reg=None, neg=False, abs_=False):
        self.idx, self.off, self.reg, self.neg, self.abs = idx, off, reg, neg, abs_


class Mem:
    def __init__(self, reg, ureg, off):
        self.reg, self.ureg, self.off = reg, ureg, off   # reg: Reg (RZ if absent), ureg: Reg or None


class SReg:
    def __init__(self, idx):
        self.idx = idx


class BarReg:
    def __init__(self, idx):
        self.idx = idx


class Target:
    def __init__(self, text):
        self.text = text


RZ = Reg('R', 255)
URZ = Reg('UR', 63)
PT = Pred('P', 7)
NOT_PT = Pred('P', 7, neg=True)
UPT = Pred('UP', 7)
NOT_UPT = Pred('UP', 7, neg=True)

# S2R/CS2R system registers (nak_private.h NAK_SV_*; SRZ reads zero).
SREGS = {
    'SR_LANEID': 0x00, 'SR_VIRTCFG': 0x02, 'SR_VIRTID': 0x03, 'SR_TID': 0x21, 'SR_TID.X': 0x21, 'SR_TID.Y': 0x22,
    'SR_TID.Z': 0x23, 'SR_CTAID.X': 0x25, 'SR_CTAID.Y': 0x26, 'SR_CTAID.Z': 0x27, 'SR_LANEMASK_EQ': 0x38,
    'SR_EQMASK': 0x38, 'SR_LANEMASK_LT': 0x39, 'SR_LTMASK': 0x39, 'SR_LANEMASK_LE': 0x3a, 'SR_LEMASK': 0x3a,
    'SR_LANEMASK_GT': 0x3b, 'SR_GTMASK': 0x3b, 'SR_LANEMASK_GE': 0x3c, 'SR_GEMASK': 0x3c, 'SR_CLOCKLO': 0x50,
    'SR_CLOCKHI': 0x51, 'SRZ': 0xff,
}

_num = r'(?:0[xX][0-9a-fA-F]+|\d+)'


def parse_int(text):
    t = text.strip()
    neg = t.startswith('-')
    if t[:1] in '+-':
        t = t[1:]
    try:
        v = int(t, 16) if t.lower().startswith('0x') else int(t, 10)
    except ValueError:
        raise AsmError(f"bad number '{text}'")
    return -v if neg else v


def parse_reg(text, allow_mods=True):
    """R5, -R5, |R5|, -|R5|, ~R5, R5.reuse, R2.64, R4.X4, UR4."""
    t = text.strip()
    neg = bnot = abs_ = False
    if t.startswith('-'):
        neg, t = True, t[1:]
    elif t.startswith('~'):
        bnot, t = True, t[1:]
    if t.startswith('|') and t.endswith('|'):
        abs_, t = True, t[1:-1]
    m = re.fullmatch(r'(UR|R)(Z|\d+)((?:\.(?:reuse|64|X1|X4|X8|X16))*)', t, re.I)
    if not m:
        return None
    file = m.group(1).upper()
    if m.group(2).upper() == 'Z':
        idx = 255 if file == 'R' else 63
    else:
        idx = int(m.group(2))
        if idx > (254 if file == 'R' else 62):
            raise AsmError(f"register {text} out of range")
    r = Reg(file, idx, neg, abs_, bnot)
    for suf in m.group(3).split('.')[1:]:
        s = suf.upper()
        if s == 'REUSE':
            r.reuse = True
        elif s == '64':
            r.is64 = True
        else:
            r.stride = {'X1': 0, 'X4': 1, 'X8': 2, 'X16': 3}[s]
    if (neg or bnot or abs_) and not allow_mods:
        raise AsmError(f"no source modifiers allowed on '{text}'")
    return r


def parse_operand(text):
    t = text.strip()
    if not t:
        raise AsmError("empty operand")
    u = t.upper()
    m = re.fullmatch(r'(!?)(UP|P)(T|[0-6])', u)
    if m:
        return Pred(m.group(2), 7 if m.group(3) == 'T' else int(m.group(3)), m.group(1) == '!')
    if u in SREGS:
        return SReg(SREGS[u])
    m = re.fullmatch(r'SR(0X[0-9A-F]+)', u)
    if m:
        return SReg(int(m.group(1), 16))
    m = re.fullmatch(r'B(\d+)', u)
    if m and int(m.group(1)) < 16:
        return BarReg(int(m.group(1)))
    r = parse_reg(t)
    if r:
        return r
    m = re.fullmatch(r'(-?)(\|?)C\[(' + _num + r')\]\[([^\]]*)\](\|?)', u)
    if m:
        neg, abs_ = m.group(1) == '-', m.group(2) == '|'
        reg, off = None, 0
        for term in [x for x in re.split(r'\+', m.group(4).replace(' ', '')) if x]:
            rr = parse_reg(term, allow_mods=False)
            if rr:
                reg = rr
            else:
                off += parse_int(term)
        return CBuf(int(m.group(3), 0), off, reg, neg, abs_)
    if t.startswith('[') and t.endswith(']'):
        inner = t[1:-1].replace(' ', '')
        reg, ureg, off = None, None, 0
        for term in re.findall(r'[+-]?[^+-]+', inner):
            rr = parse_reg(term.lstrip('+'), allow_mods=False)
            if rr and rr.file == 'R':
                if reg:
                    raise AsmError(f"two registers in address {t}")
                reg = rr
            elif rr:
                if ureg:
                    raise AsmError(f"two uniform registers in address {t}")
                ureg = rr
            else:
                off += parse_int(term)
        return Mem(reg or Reg('R', 255), ureg, off)
    m = re.fullmatch(r'[+-]?(0X[0-9A-F]+|\d+)', u)
    if m:
        return Imm(t, False, parse_int(t))
    if re.fullmatch(r'[+-]?(\d+\.\d*|\.\d+|\d+)(E[+-]?\d+)?', u) or re.fullmatch(r'[+-]?(INF|QNAN|NAN)', u):
        return Imm(t, True, float(u.replace('QNAN', 'NAN')))
    if re.fullmatch(r'[A-Za-z_.$][\w.$]*', t) or t == '.' or (t.startswith('`(') and t.endswith(')')):
        return Target(t[2:-1] if t.startswith('`(') else t)
    raise AsmError(f"cannot parse operand '{text}'")


def split_operands(text):
    out, depth, cur = [], 0, ''
    for ch in text:
        if ch == '[':
            depth += 1
        elif ch == ']':
            depth -= 1
        if ch == ',' and depth == 0:
            out.append(cur)
            cur = ''
        else:
            cur += ch
    if cur.strip():
        out.append(cur)
    return [x.strip() for x in out]


# --------------------------------------------------------------------------------------------------------------
# Instruction word + NAK's encoder helpers


class Enc:
    """One 128-bit instruction plus what the scheduler needs to know about it."""

    def __init__(self, sm=75):
        self.sm = sm
        self.v = 0
        self.reuse = 0
        self.defs = []       # registers written: ('R', n) / ('P', n) / ('UR', n) / ('UP', n)
        self.uses = []       # (register, reader class)
        self.rclass = 'alu'  # reader class of this op's sources
        self.wclass = 'alu'  # writer class (fixed latency) or 'var' (needs a scoreboard)
        self.flow = None     # 'branch', 'exit', 'sync' (BAR/MEMBAR/BSSY/BSYNC/WARPSYNC)
        self.exec_lat = 1
        self.yld = False

    # bit access -------------------------------------------------------------------------------------------
    def field(self, lo, hi, val):
        w = hi - lo
        mask = (1 << w) - 1
        if val < 0:
            if val < -(1 << (w - 1)):
                raise AsmError(f"value {val} does not fit in {w} signed bits")
            val &= mask
        if val > mask:
            raise AsmError(f"value {val:#x} does not fit in bits {lo}..{hi - 1}")
        self.v = (self.v & ~(mask << lo)) | (val << lo)

    def bit(self, b, on=True):
        self.field(b, b + 1, 1 if on else 0)

    # dependency bookkeeping ---------------------------------------------------------------------------------
    def use(self, r, n=1, cls=None):
        if isinstance(r, Reg) and not r.zero:
            for i in range(n):
                self.uses.append(((r.file, r.idx + i), cls or self.rclass))
        elif isinstance(r, Pred) and r.idx != 7:
            self.uses.append(((r.file, r.idx), cls or self.rclass))

    def define(self, r, n=1):
        if isinstance(r, Reg) and not r.zero:
            for i in range(n):
                self.defs.append((r.file, r.idx + i))
        elif isinstance(r, Pred) and r.idx != 7:
            self.defs.append((r.file, r.idx))

    # NAK SM70Encoder helpers ---------------------------------------------------------------------------------
    def set_opcode(self, op):
        self.field(0, 12, op)

    def set_reg(self, lo, r, n=1):
        if not isinstance(r, Reg) or r.file != 'R':
            raise AsmError(f"expected a GPR, got {r}")
        self.field(lo, lo + 8, r.idx)
        if r.reuse:
            slot = {24: 0, 32: 1, 64: 2}.get(lo)
            if slot is None:
                raise AsmError(".reuse is not possible on this operand")
            self.reuse |= 1 << slot

    def set_ureg(self, lo, r):
        if not isinstance(r, Reg) or r.file != 'UR':
            raise AsmError(f"expected a uniform register, got {r}")
        self.field(lo, lo + 6, r.idx)

    def set_pred_reg(self, lo, p):
        self.field(lo, lo + 3, p.idx)

    def set_pred_src(self, lo, not_bit, p, file='P'):
        if not isinstance(p, Pred) or p.file != file:
            raise AsmError(f"expected a {file} predicate, got {p}")
        self.set_pred_reg(lo, p)
        self.bit(not_bit, p.neg)
        self.use(p)

    def set_rev_pred_src(self, lo, not_bit, p):
        if not isinstance(p, Pred) or p.file != 'P':
            raise AsmError(f"expected a predicate, got {p}")
        self.field(lo, lo + 3, 7 - p.idx)
        self.bit(not_bit, p.neg)
        self.use(p)

    def set_pred_dst(self, lo, p, file='P'):
        p = p or (PT if file == 'P' else UPT)
        if not isinstance(p, Pred) or p.file != file or p.neg:
            raise AsmError(f"expected a {file} predicate destination, got {p}")
        self.set_pred_reg(lo, p)
        self.define(p)

    def set_dst(self, r, n=1):
        r = r or RZ
        self.set_reg(16, r)
        self.define(r, n)

    def set_udst(self, r):
        self.set_ureg(16, r or URZ)
        self.define(r or URZ)

    def set_reg_src(self, lo, r, n=1):
        if r.neg or r.abs or r.bnot:
            raise AsmError(f"no source modifiers allowed on {r}")
        self.set_reg(lo, r)
        self.use(r, n)

    def set_src_cb(self, lo, cb):
        self.field(lo + 6, lo + 22, cb.off)
        self.field(lo + 22, lo + 27, cb.idx)

    def set_rel_offset(self, lo, hi, offset):
        self.field(lo, hi, offset)

    def set_instr_deps(self, ctrl):
        stall, yld, wr, rd, wait, reuse = ctrl
        self.field(105, 109, stall)
        self.bit(109, yld)
        self.field(110, 113, 7 if wr is None else wr)
        self.field(113, 116, 7 if rd is None else rd)
        self.field(116, 122, wait)
        self.field(122, 126, reuse)

    # ALU source encoding (encode_alu_base) -----------------------------------------------------------------------
    def _alu_reg(self, lo, abs_bit, neg_bit, r, uniform):
        if uniform:
            self.set_ureg(lo, r)
        else:
            self.set_reg(lo, r)
        self.bit(abs_bit, r.abs)
        self.bit(neg_bit, r.neg or r.bnot)

    def _alu_ureg(self, r):
        self.set_ureg(32, r)
        self.bit(62, r.abs)
        self.bit(63, r.neg or r.bnot)
        self.bit(91, True)

    def _alu_imm(self, imm):
        self.field(32, 64, imm & 0xffffffff)

    def _alu_cb(self, cb):
        if cb.reg is not None:
            raise AsmError("ALU constant operands cannot be register-indexed (use LDC)")
        self.set_src_cb(32, cb)
        self.bit(62, cb.abs)
        self.bit(63, cb.neg)

    def alu(self, opcode, dst, s0, s1, s2, uniform=False, imm_kind='int', widths=(1, 1, 1), dst_n=1):
        """NAK encode_alu_base / encode_ualu_base. s0/s1/s2: operand or None; imm_kind for immediates."""
        if dst is not False:
            if uniform:
                self.set_udst(dst)
            else:
                self.set_dst(dst, dst_n)
        rf = 'UR' if uniform else 'R'

        def kind(s):
            if s is None:
                return None
            if isinstance(s, Reg):
                if s.file == rf:
                    return 'reg'
                if not uniform and s.file == 'UR':
                    return 'ureg'
            if isinstance(s, Imm):
                return 'imm'
            if isinstance(s, CBuf) and not uniform:
                return 'cb'
            raise AsmError(f"invalid ALU operand {s}")

        k0, k1, k2 = kind(s0), kind(s1), kind(s2)
        if k0 not in (None, 'reg'):
            raise AsmError(f"first source must be a register, got {s0}")
        if uniform:
            self.bit(91, True)
        if s0 is not None:
            self._alu_reg(24, 73, 72, s0, uniform)
            self.use(s0, widths[0])
        if k2 in (None, 'reg'):
            if s2 is not None:
                self._alu_reg(64, 74, 75, s2, uniform)
                self.use(s2, widths[2])
            if k1 is None:
                form = 1
            elif k1 == 'reg':
                if uniform:
                    self._alu_ureg(s1)
                else:
                    self._alu_reg(32, 62, 63, s1, False)
                form = 1
            elif k1 == 'ureg':
                self._alu_ureg(s1)
                form = 6
            elif k1 == 'imm':
                self._alu_imm(imm_bits(s1, imm_kind))
                form = 4
            else:
                self._alu_cb(s1)
                form = 5
            if s1 is not None:
                self.use(s1, widths[1])
        else:
            if k1 not in (None, 'reg'):
                raise AsmError("only one of the 2nd/3rd sources may be an immediate, constant or uniform register")
            if k2 == 'ureg':
                self._alu_ureg(s2)
                form = 7
            elif k2 == 'imm':
                self._alu_imm(imm_bits(s2, imm_kind))
                form = 2
            else:
                self._alu_cb(s2)
                form = 3
            self.use(s2, widths[2])
            if s1 is not None:
                self._alu_reg(64, 74, 75, s1, uniform)
                self.use(s1, widths[1])
        self.field(0, 9, opcode)
        self.field(9, 12, form)


def imm_bits(imm, kind):
    """32-bit pattern of an immediate. kind: int, f32, f64 (high 32 bits), or f16."""
    if kind == 'int' or not imm.is_float and imm.text.strip().lstrip('+-').lower().startswith('0x'):
        v = imm.value
        if isinstance(v, float):
            raise AsmError(f"integer immediate expected, got {imm.text}")
        if v < -(1 << 31) or v > 0xffffffff:
            raise AsmError(f"immediate {imm.text} does not fit in 32 bits")
        return v & 0xffffffff
    v = float(imm.value)
    if kind == 'f32':
        return struct.unpack('<I', struct.pack('<f', v))[0]
    if kind == 'f64':
        bits = struct.unpack('<Q', struct.pack('<d', v))[0]
        if bits & 0xffffffff:
            raise AsmError(f"{imm.text} is not exact in the 32-bit double immediate (high half only)")
        return bits >> 32
    raise AsmError(f"immediate kind {kind}")


# --------------------------------------------------------------------------------------------------------------
# Modifier handling


class Mods:
    def __init__(self, mods, op):
        self.left = [m.upper() for m in mods]
        self.op = op

    def has(self, *names):
        for n in names:
            if n in self.left:
                self.left.remove(n)
                return True
        return False

    def one(self, table, default=None, what='modifier'):
        found = [m for m in self.left if m in table]
        if len(found) > 1:
            raise AsmError(f"{self.op}: conflicting {what}s {found}")
        if found:
            self.left.remove(found[0])
            return table[found[0]]
        if default is None:
            raise AsmError(f"{self.op}: missing {what} (one of {', '.join(table)})")
        return default

    def done(self):
        if self.left:
            raise AsmError(f"{self.op}: unknown modifier(s) .{' .'.join(self.left)}")


INT_CMP = {'F': 0, 'LT': 1, 'EQ': 2, 'LE': 3, 'GT': 4, 'NE': 5, 'GE': 6, 'T': 7}
FLOAT_CMP = {'LT': 1, 'EQ': 2, 'LE': 3, 'GT': 4, 'NE': 5, 'GE': 6, 'NUM': 7, 'NAN': 8, 'LTU': 9, 'EQU': 10,
             'LEU': 11, 'GTU': 12, 'NEU': 13, 'GEU': 14}
SET_OP = {'AND': 0, 'OR': 1, 'XOR': 2}
RND = {'RN': 0, 'RM': 1, 'RP': 2, 'RZ': 3, 'FLOOR': 1, 'CEIL': 2, 'TRUNC': 3}
INT_TYPES = {'U8': (8, False), 'S8': (8, True), 'U16': (16, False), 'S16': (16, True), 'U32': (32, False),
             'S32': (32, True), 'U64': (64, False), 'S64': (64, True)}
FLOAT_TYPES = {'F16': 16, 'F32': 32, 'F64': 64}
MEM_TYPE = {'U8': 0, 'S8': 1, 'U16': 2, 'S16': 3, '32': 4, '64': 5, '128': 6}
MEM_REGS = {0: 1, 1: 1, 2: 1, 3: 1, 4: 1, 5: 2, 6: 4}
EVICT = {'EF': 0, 'EN': 1, 'EL': 2, 'LU': 3, 'EU': 4, 'NA': 5}
SCOPE = {'CTA': 0, 'SM': 1, 'GPU': 2, 'SYS': 3}
ATOM_OP = {'ADD': 0, 'MIN': 1, 'MAX': 2, 'INC': 3, 'DEC': 4, 'AND': 5, 'OR': 6, 'XOR': 7, 'EXCH': 8}
ATOM_TYPE = {'S32': 1, '64': 2, 'U64': 2, 'F32': 3, 'F16X2': 4, 'S64': 5, 'F64': 6}   # U32 = 0 (default)
ATOM_REGS = {0: 1, 1: 1, 2: 2, 3: 1, 4: 1, 5: 2, 6: 2}


def want(ops, n, op, lo=None):
    lo = n if lo is None else lo
    if not lo <= len(ops) <= n:
        raise AsmError(f"{op}: expected {lo if lo == n else f'{lo}-{n}'} operands, got {len(ops)}")


def as_reg(o, op, file='R'):
    if not isinstance(o, Reg) or o.file != file:
        raise AsmError(f"{op}: expected a{'n' if file == 'R' else ''} {'GPR' if file == 'R' else 'uniform register'}, "
                       f"got '{getattr(o, 'text', o)}'")
    return o


def as_pred(o, op, file='P'):
    if not isinstance(o, Pred) or o.file != file:
        raise AsmError(f"{op}: expected a {file} predicate")
    return o


def as_imm(o, op, lo=0, hi=0xffffffff):
    if not isinstance(o, Imm) or o.is_float:
        raise AsmError(f"{op}: expected an integer immediate")
    if not lo <= o.value <= hi:
        raise AsmError(f"{op}: immediate {o.text} out of range")
    return o.value


def lead_preds(ops, maxn):
    """Split leading predicate operands (destinations) off an operand list."""
    preds = []
    while ops and isinstance(ops[0], Pred) and len(preds) < maxn:
        preds.append(ops.pop(0))
    return preds


def mem_order(e, m, default_scope=None):
    """sm_75 memory order (NAK set_mem_order for sm < 80): scope 77..79, order 79..81.
    Default = weak (CTA scope, as NAK). .STRONG.<scope> = strong, .CONSTANT, .MMIO. nvcc: a scope without .STRONG keeps
    the weak order with that scope (CUDA 10/11 print plain stores as STG.E.SYS)."""
    if m.has('CONSTANT'):
        order, scope = 0, 3
    elif m.has('MMIO'):
        order, scope = 3, m.one(SCOPE, 3, 'scope')
    elif m.has('STRONG'):
        order, scope = 2, m.one(SCOPE, None, 'scope')
    else:
        m.has('WEAK')
        order, scope = 1, m.one(SCOPE, 0 if default_scope is None else default_scope, 'scope')
    e.field(77, 79, scope)
    e.field(79, 81, order)


def global_addr(e, mem, op, m, size_bit_reg, ugpr_lo, ugpr_size_bit, force_ugpr=False):
    """Global address: non-UGPR form (nvcc, R + .E) unless a UR term is used (NAK's UGPR form). Returns ugpr."""
    is_e = m.has('E')
    ugpr = force_ugpr or mem.ureg is not None
    e.set_reg(24, mem.reg)
    if ugpr:
        e.field(ugpr_lo, ugpr_lo + 6, (mem.ureg or URZ).idx)
        e.bit(size_bit_reg, mem.reg.is64)
        e.bit(ugpr_size_bit, is_e or mem.ureg is None)
        e.bit(91, True)
        e.use(mem.ureg or URZ, 2 if (is_e or mem.ureg is None) else 1)
    else:
        e.bit(ugpr_size_bit, is_e or mem.reg.is64)
    e.use(mem.reg, 2 if (mem.reg.is64 or (is_e and not ugpr)) else 1)
    if mem.reg.stride:
        raise AsmError(f"{op}: no stride on global addresses")
    return ugpr


def shared_addr(e, mem, op, ureg_lo, stride_ok):
    e.set_reg(24, mem.reg)
    e.use(mem.reg)
    if mem.reg.is64:
        raise AsmError(f"{op}: shared/local addresses are 32-bit")
    e.set_ureg(ureg_lo, mem.ureg or URZ)
    e.use(mem.ureg or URZ)
    e.bit(91, True)
    if mem.reg.stride and not stride_ok:
        raise AsmError(f"{op}: no stride here")
    return mem.reg.stride


# --------------------------------------------------------------------------------------------------------------
# Instruction encoders (one per mnemonic; ports of NAK's SM70Op::encode)

OPS = {}


def op(*names):
    def deco(f):
        for n in names:
            OPS[n] = f
        return f
    return deco


@op('MOV', 'UMOV')
def _mov(e, name, m, ops):
    m.done()
    if name == 'UMOV':
        want(ops, 2, name)
        e.set_opcode(0xc82)
        e.set_udst(as_reg(ops[0], name, 'UR'))
        src = ops[1]
        if isinstance(src, Reg) and src.file == 'UR':
            e._alu_ureg(src)
            e.use(src)
            form = 6
        else:
            e._alu_imm(imm_bits(src, 'int'))
            form = 4
        e.field(9, 12, form)
        e.wclass = 'udp'
        return
    want(ops, 3, name, 2)
    e.alu(0x002, as_reg(ops[0], name), None, ops[1], None)
    e.field(72, 76, as_imm(ops[2], name, 0, 15) if len(ops) > 2 else 0xf)


@op('S2R', 'S2UR')
def _s2r(e, name, m, ops):
    m.done()
    want(ops, 2, name)
    if not isinstance(ops[1], SReg):
        raise AsmError(f"{name}: expected a system register")
    if name == 'S2UR':
        e.set_opcode(0x9c3)
        e.set_udst(as_reg(ops[0], name, 'UR'))
    else:
        e.set_opcode(0x919)
        e.set_dst(as_reg(ops[0], name))
    e.field(72, 80, ops[1].idx)
    e.wclass = 'var'


@op('CS2R')
def _cs2r(e, name, m, ops):
    is32 = m.has('32')
    m.done()
    want(ops, 2, name)
    if not isinstance(ops[1], SReg):
        raise AsmError(f"{name}: expected a system register")
    e.set_opcode(0x805)
    e.set_dst(as_reg(ops[0], name), 1 if is32 else 2)
    e.field(72, 80, ops[1].idx)
    e.bit(80, not is32)
    e.wclass = 'alu' if is32 else 'disp64'


@op('R2UR')
def _r2ur(e, name, m, ops):
    m.done()
    want(ops, 2, name)
    e.set_opcode(0x3c2)
    e.set_udst(as_reg(ops[0], name, 'UR'))
    e.set_reg_src(24, as_reg(ops[1], name))
    e.set_pred_dst(81, None)
    e.wclass = 'var'


@op('IADD3', 'UIADD3')
def _iadd3(e, name, m, ops):
    x = m.has('X')
    m.done()
    u = name[0] == 'U'
    pf = 'UP' if u else 'P'
    dst = as_reg(ops.pop(0), name, 'UR' if u else 'R')
    ovf = lead_preds(ops, 2)
    carry = []
    while ops and isinstance(ops[-1], Pred):
        carry.insert(0, ops.pop())
    if len(ops) != 3 or (carry and not x) or len(carry) > 2:
        raise AsmError(f"{name}: expected Rd, [Pd, [Pd,]] a, b, c{', Pc[, Pc]' if x else ''}")
    if all(isinstance(x, (Reg, CBuf)) and x.neg for x in ops[:2]):
        raise AsmError(f"{name}: at most one of the first two sources may be negated")
    if any(isinstance(x, Reg) and (x.bnot or x.abs) for x in ops):
        raise AsmError(f"{name}: only '-' modifiers")
    e.alu(0x090 if u else 0x010, dst, ops[0], ops[1], ops[2], uniform=u)
    notpt = NOT_UPT if u else NOT_PT
    c0 = carry[0] if carry else notpt
    c1 = carry[1] if len(carry) > 1 else notpt
    e.set_pred_src(87, 90, c0, pf)
    e.set_pred_src(77, 80, c1, pf)
    e.bit(74, x)
    e.set_pred_dst(81, ovf[0] if ovf else None, pf)
    e.set_pred_dst(84, ovf[1] if len(ovf) > 1 else None, pf)
    e.wclass = 'udp' if u else 'alu'


@op('IMAD', 'UIMAD')
def _imad(e, name, m, ops):
    wide = m.has('WIDE')
    signed = not m.has('U32')
    m.has('S32')
    # cuobjdump display aliases with no bits of their own (IMAD.MOV.U32 Rd, RZ, RZ, x = IMAD.U32 ...)
    alias = [m.has(a) for a in ('MOV', 'SHL', 'IADD')]
    if sum(alias) > 1 or (wide and any(alias)):
        raise AsmError(f"{name}: conflicting modifiers")
    m.done()
    want(ops, 4, name)
    u = name[0] == 'U'
    if u and wide:
        raise AsmError("UIMAD.WIDE is not supported")
    e.rclass = 'fma'
    if wide:
        # Rd and c are 64-bit pairs; reader classes per NAK: a/b = IMADWideAB, c = IMADWideLower
        e.rclass = 'wideab'
        c = ops[3]
        e.alu(0x025, as_reg(ops[0], name), ops[1], ops[2], c, dst_n=2, widths=(1, 1, 2))
        ab = {('R', x.idx) for x in ops[1:3] if isinstance(x, Reg)}
        if isinstance(c, Reg) and c.file == 'R':
            cregs = {('R', c.idx), ('R', c.idx + 1)}
            e.uses = [(r, 'widec' if r in cregs and r not in ab else cl) for r, cl in e.uses]
        e.wclass = 'wide'
    else:
        e.alu(0x0a4 if u else 0x024, as_reg(ops[0], name, 'UR' if u else 'R'), ops[1], ops[2], ops[3], uniform=u)
        e.wclass = 'udp' if u else 'fma'
    e.set_pred_dst(81, None, 'UP' if u else 'P')
    e.bit(73, signed)
    # nvcc: carry-in predicate = !PT (NAK leaves 0); this is the form that ran on the T2000
    e.field(87, 90, 7)
    e.bit(90, True)


@op('ISETP', 'UISETP')
def _isetp(e, name, m, ops):
    cmp_ = m.one(INT_CMP, what='comparison')
    signed = not m.has('U32')
    m.has('S32')
    setop = m.one(SET_OP, what='boolean op (.AND/.OR/.XOR)')
    ex = m.has('EX')
    m.done()
    u = name[0] == 'U'
    pf = 'UP' if u else 'P'
    want(ops, 6, name, 5)
    e.alu(0x08c if u else 0x00c, False, ops[2], ops[3], None, uniform=u)
    e.set_pred_src(68, 71, ops[5] if len(ops) > 5 else (UPT if u else PT), pf)
    e.set_pred_src(87, 90, as_pred(ops[4], name, pf), pf)
    e.bit(72, ex)
    e.bit(73, signed)
    e.field(74, 76, setop)
    e.field(76, 79, cmp_)
    e.set_pred_dst(81, as_pred(ops[0], name, pf), pf)
    e.set_pred_dst(84, as_pred(ops[1], name, pf), pf)
    e.wclass = 'udp' if u else 'alu'


@op('LOP3', 'ULOP3')
def _lop3(e, name, m, ops):
    if not m.has('LUT'):
        raise AsmError(f"{name}: write {name}.LUT")
    pand = m.has('PAND')
    m.done()
    u = name[0] == 'U'
    pf = 'UP' if u else 'P'
    pd = lead_preds(ops, 1)
    q = ops.pop() if ops and isinstance(ops[-1], Pred) else (NOT_UPT if u else NOT_PT)
    want(ops, 5, name)
    e.alu(0x092 if u else 0x012, as_reg(ops[0], name, 'UR' if u else 'R'), ops[1], ops[2], ops[3], uniform=u)
    e.set_pred_src(87, 90, q, pf)
    e.field(72, 80, as_imm(ops[4], name, 0, 255))
    e.bit(80, pand)
    e.set_pred_dst(81, pd[0] if pd else None, pf)
    e.wclass = 'udp' if u else 'alu'


@op('SHF', 'USHF')
def _shf(e, name, m, ops):
    d = m.one({'L': False, 'R': True}, what='direction (.L/.R)')
    wrap = m.has('W')
    dt = m.one({'S64': 0, 'U64': 1, 'S32': 2, 'U32': 3}, what='type')
    hi = m.has('HI')
    m.done()
    want(ops, 4, name)
    u = name[0] == 'U'
    e.alu(0x099 if u else 0x019, as_reg(ops[0], name, 'UR' if u else 'R'), ops[1], ops[2], ops[3], uniform=u)
    e.field(73, 75, dt)
    e.bit(75, wrap)
    e.bit(76, d)
    e.bit(80, hi)
    e.wclass = 'udp' if u else 'alu'


@op('LEA', 'ULEA')
def _lea(e, name, m, ops):
    hi = m.has('HI')
    x = m.has('X')
    m.done()
    u = name[0] == 'U'
    pf = 'UP' if u else 'P'
    rf = 'UR' if u else 'R'
    dst = as_reg(ops.pop(0), name, rf)
    ovf = lead_preds(ops, 1)
    carry = ops.pop() if x and ops and isinstance(ops[-1], Pred) else None
    if x and carry is None:
        raise AsmError(f"{name}.X needs a carry predicate as the last operand")
    want(ops, 4 if hi else 3, name)
    a, b = ops[0], ops[1]
    if not isinstance(a, Reg):
        raise AsmError(f"{name}: first source must be a register")
    inter = a.neg or a.bnot
    a = Reg(a.file, a.idx, reuse=a.reuse)
    c = ops[2] if hi else (URZ if u else RZ)
    shift = as_imm(ops[-1], name, 0, 31)
    e.alu(0x091 if u else 0x011, dst, a, b, c, uniform=u)
    if x:
        e.set_pred_src(87, 90, carry, pf)
    else:
        e.set_pred_src(87, 90, NOT_UPT if u else NOT_PT, pf)   # nvcc: unused carry-in = !PT (NAK leaves 0)
    e.bit(72, inter)
    e.field(75, 80, shift)
    e.bit(80, hi)
    e.set_pred_dst(81, ovf[0] if ovf else None, pf)
    e.bit(74, x)
    e.wclass = 'udp' if u else 'alu'


@op('SEL', 'USEL')
def _sel(e, name, m, ops):
    m.done()
    want(ops, 4, name)
    u = name[0] == 'U'
    e.alu(0x087 if u else 0x007, as_reg(ops[0], name, 'UR' if u else 'R'), ops[1], ops[2], None, uniform=u)
    e.set_pred_src(87, 90, ops[3], 'UP' if u else 'P')
    e.wclass = 'udp' if u else 'alu'


@op('PRMT', 'UPRMT')
def _prmt(e, name, m, ops):
    mode = m.one({'F4E': 1, 'B4E': 2, 'RC8': 3, 'ECL': 4, 'ECR': 5, 'RC16': 6}, 0, 'mode')
    m.done()
    want(ops, 4, name)
    u = name[0] == 'U'
    e.alu(0x096 if u else 0x016, as_reg(ops[0], name, 'UR' if u else 'R'), ops[1], ops[2], ops[3], uniform=u)
    e.field(72, 75, mode)
    e.wclass = 'udp' if u else 'alu'


@op('POPC', 'FLO', 'BREV', 'IABS')
def _unary_int(e, name, m, ops):
    sh = name == 'FLO' and m.has('SH')
    signed = True
    if name == 'FLO':
        signed = not m.has('U32')
        m.has('S32')
    m.done()
    want(ops, 2, name)
    opc = {'POPC': 0x109, 'FLO': 0x100, 'BREV': 0x101, 'IABS': 0x013}[name]
    src = ops[1]
    if isinstance(src, Reg) and src.bnot and name not in ('POPC', 'FLO'):
        raise AsmError(f"{name}: no ~ modifier")
    e.alu(opc, as_reg(ops[0], name), None, src, None)
    if name == 'FLO':
        e.set_pred_dst(81, None)
        e.bit(74, sh)
        e.bit(73, signed)
    e.wclass = 'alu' if name == 'IABS' else 'var'


@op('IMNMX')
def _imnmx(e, name, m, ops):
    signed = not m.has('U32')
    m.has('S32')
    m.done()
    want(ops, 4, name)
    e.alu(0x017, as_reg(ops[0], name), ops[1], ops[2], None)
    e.set_pred_src(87, 90, ops[3])
    e.bit(73, signed)


@op('BMSK')
def _bmsk(e, name, m, ops):
    wrap = m.has('W')
    m.done()
    want(ops, 3, name)
    e.alu(0x01b, as_reg(ops[0], name), ops[1], ops[2], None)
    e.bit(75, wrap)


@op('SGXT')
def _sgxt(e, name, m, ops):
    signed = not m.has('U32')
    m.has('S32')
    wrap = m.has('W')
    m.done()
    want(ops, 3, name)
    e.alu(0x01a, as_reg(ops[0], name), ops[1], ops[2], None)
    e.bit(73, signed)
    e.bit(75, wrap)


@op('IDP')
def _idp(e, name, m, ops):
    if not m.has('4A'):
        raise AsmError("write IDP.4A.<S8|U8>.<S8|U8>")
    t = [x for x in m.left if x in ('S8', 'U8')]
    if len(t) != 2:
        raise AsmError("IDP.4A needs two source types (.S8/.U8)")
    m.left = [x for x in m.left if x not in ('S8', 'U8')]
    m.done()
    want(ops, 4, name)
    e.rclass = 'fma'
    e.alu(0x026, as_reg(ops[0], name), ops[1], ops[2], ops[3])
    e.bit(73, t[0] == 'S8')
    e.bit(74, t[1] == 'S8')
    e.wclass = 'fma'


def _frnd_mods(m):
    return m.one({'RN': 0, 'RM': 1, 'RP': 2, 'RZ': 3}, 0, 'rounding')


@op('FADD', 'FMUL', 'FFMA')
def _fop(e, name, m, ops):
    ftz = m.has('FTZ')
    sat = m.has('SAT')
    fmz = name != 'FADD' and m.has('FMZ')
    rnd = _frnd_mods(m)
    m.done()
    e.rclass = 'fma'
    if name == 'FADD':
        want(ops, 3, name)
        if isinstance(ops[2], Reg) and ops[2].file == 'R':
            e.alu(0x021, as_reg(ops[0], name), ops[1], ops[2], None, imm_kind='f32')
        else:
            e.alu(0x021, as_reg(ops[0], name), ops[1], RZ, ops[2], imm_kind='f32')
    elif name == 'FMUL':
        want(ops, 3, name)
        e.alu(0x020, as_reg(ops[0], name), ops[1], ops[2], RZ, imm_kind='f32')
        e.field(84, 87, 4)
    else:
        want(ops, 4, name)
        e.alu(0x023, as_reg(ops[0], name), ops[1], ops[2], ops[3], imm_kind='f32')
    e.bit(76, fmz)
    e.bit(77, sat)
    e.field(78, 80, rnd)
    e.bit(80, ftz)
    e.wclass = 'fma'


@op('FMNMX')
def _fmnmx(e, name, m, ops):
    ftz = m.has('FTZ')
    m.done()
    want(ops, 4, name)
    e.alu(0x009, as_reg(ops[0], name), ops[1], ops[2], None, imm_kind='f32')
    e.set_pred_src(87, 90, ops[3])
    e.bit(80, ftz)
    e.bit(65, False)


@op('FSETP', 'FSET')
def _fsetp(e, name, m, ops):
    if name == 'FSET' and not m.has('BF'):
        raise AsmError("only FSET.BF is supported")
    cmp_ = m.one(FLOAT_CMP, what='comparison')
    ftz = m.has('FTZ')
    setop = m.one(SET_OP, what='boolean op (.AND/.OR/.XOR)')
    m.done()
    if name == 'FSET':
        if setop != 0:
            raise AsmError("FSET.BF supports only .AND")
        want(ops, 4, name)
        e.alu(0x00a, as_reg(ops[0], name), ops[1], ops[2], None, imm_kind='f32')
        e.set_pred_src(87, 90, as_pred(ops[3], name))
    else:
        want(ops, 5, name)
        e.alu(0x00b, False, ops[2], ops[3], None, imm_kind='f32')
        e.set_pred_dst(81, as_pred(ops[0], name))
        e.set_pred_dst(84, as_pred(ops[1], name))
        e.set_pred_src(87, 90, as_pred(ops[4], name))
        e.field(74, 76, setop)
    e.field(76, 80, cmp_)
    e.bit(80, ftz)


@op('MUFU')
def _mufu(e, name, m, ops):
    fn = m.one({'COS': 0, 'SIN': 1, 'EX2': 2, 'LG2': 3, 'RCP': 4, 'RSQ': 5, 'RCP64H': 6, 'RSQ64H': 7, 'SQRT': 8,
                'TANH': 9}, what='function')
    f16 = m.has('F16')
    m.done()
    want(ops, 2, name)
    e.rclass = 'dec'
    e.alu(0x108, as_reg(ops[0], name), None, ops[1], None, imm_kind='f32')
    e.bit(73, f16)
    e.field(74, 80, fn)
    e.wclass = 'var'


def _types(m, table):
    found = [x for x in m.left if x in table]
    m.left = [x for x in m.left if x not in table]
    return [table[x] if not isinstance(table[x], tuple) else table[x] for x in found]


def _log2b(bits):
    return {8: 0, 16: 1, 32: 2, 64: 3}[bits]


@op('F2I', 'I2F', 'F2F', 'FRND')
def _cvt(e, name, m, ops):
    ftz = m.has('FTZ')
    ntz = name == 'F2I' and m.has('NTZ')
    rnd = m.one(RND, 0, 'rounding')
    ints = _types(m, INT_TYPES)
    floats = _types(m, FLOAT_TYPES)
    m.done()
    want(ops, 2, name)
    e.rclass = 'dec'
    if name == 'F2I':
        if len(ints) > 1 or len(floats) > 1:
            raise AsmError("F2I takes one integer (dst) and one float (src) type")
        dbits, dsigned = ints[0] if ints else (32, True)
        sbits = floats[0] if floats else 32
        opc = 0x105 if dbits <= 32 and sbits <= 32 else 0x111
        e.alu(opc, as_reg(ops[0], name), None, ops[1], None, imm_kind='f64' if sbits == 64 else 'f32',
              widths=(1, sbits // 32 or 1, 1), dst_n=dbits // 32 or 1)
        e.bit(72, dsigned)
        e.field(75, 77, _log2b(dbits))
        e.bit(77, ntz)
        e.field(84, 86, _log2b(sbits))
    elif name == 'I2F':
        if len(ints) > 1 or len(floats) > 1:
            raise AsmError("I2F takes one float (dst) and one integer (src) type")
        dbits = floats[0] if floats else 32
        sbits, ssigned = ints[0] if ints else (32, True)
        opc = 0x106 if dbits <= 32 and sbits <= 32 else 0x112
        e.alu(opc, as_reg(ops[0], name), None, ops[1], None, widths=(1, sbits // 32 or 1, 1), dst_n=dbits // 32 or 1)
        e.field(60, 62, 0)
        e.bit(74, ssigned)
        e.field(75, 77, _log2b(dbits))
        e.field(84, 86, _log2b(sbits))
    elif name == 'F2F':
        if ints or len(floats) != 2:
            raise AsmError("write F2F.<dst float type>.<src float type>")
        dbits, sbits = floats
        opc = 0x104 if dbits <= 32 and sbits <= 32 else 0x110
        e.alu(opc, as_reg(ops[0], name), None, ops[1], None, imm_kind='f64' if sbits == 64 else 'f32',
              widths=(1, sbits // 32 or 1, 1), dst_n=dbits // 32 or 1)
        e.field(75, 77, _log2b(dbits))
        e.field(84, 86, _log2b(sbits))
    else:
        if ints or len(floats) > 1:
            raise AsmError("FRND takes at most one float type")
        bits = floats[0] if floats else 32
        opc = 0x107 if bits <= 32 else 0x113
        e.alu(opc, as_reg(ops[0], name), None, ops[1], None, imm_kind='f64' if bits == 64 else 'f32',
              widths=(1, bits // 32 or 1, 1), dst_n=bits // 32 or 1)
        e.field(75, 77, _log2b(bits))
        e.field(84, 86, _log2b(bits))
    e.field(78, 80, rnd)
    if name != 'I2F':
        e.bit(80, ftz)
    elif ftz:
        raise AsmError("I2F has no .FTZ")
    e.wclass = 'var'


@op('DADD', 'DMUL', 'DFMA')
def _dop(e, name, m, ops):
    rnd = _frnd_mods(m)
    m.done()
    e.rclass = 'dec'
    w = (2, 2, 2)
    if name == 'DADD':
        want(ops, 3, name)
        e.alu(0x029, as_reg(ops[0], name), ops[1], None, ops[2], imm_kind='f64', widths=w, dst_n=2)
    elif name == 'DMUL':
        want(ops, 3, name)
        e.alu(0x028, as_reg(ops[0], name), ops[1], ops[2], None, imm_kind='f64', widths=w, dst_n=2)
    else:
        want(ops, 4, name)
        e.alu(0x02b, as_reg(ops[0], name), ops[1], ops[2], ops[3], imm_kind='f64', widths=w, dst_n=2)
    e.field(78, 80, rnd)
    e.wclass = 'var'


@op('DSETP')
def _dsetp(e, name, m, ops):
    cmp_ = m.one(FLOAT_CMP, what='comparison')
    setop = m.one(SET_OP, what='boolean op (.AND/.OR/.XOR)')
    m.done()
    want(ops, 5, name)
    e.rclass = 'dec'
    if isinstance(ops[3], Reg) and ops[3].file == 'R':
        e.alu(0x02a, False, ops[2], ops[3], None, imm_kind='f64', widths=(2, 2, 2))
    else:
        e.alu(0x02a, False, ops[2], None, ops[3], imm_kind='f64', widths=(2, 2, 2))
    e.field(74, 76, setop)
    e.field(76, 80, cmp_)
    e.set_pred_dst(81, as_pred(ops[0], name))
    e.set_pred_dst(84, as_pred(ops[1], name))
    e.set_pred_src(87, 90, as_pred(ops[4], name))
    e.wclass = 'var'


def _mem_size(m):
    return m.one(MEM_TYPE, 4, 'size')


@op('LDG', 'STG')
def _ldg(e, name, m, ops):
    mt = _mem_size(m)
    ev = m.one(EVICT, 1, 'eviction priority')
    mem_order(e, m)
    e.rclass = 'dec'
    if name == 'LDG':
        pred = ops.pop() if len(ops) == 3 and isinstance(ops[-1], Pred) else None
        want(ops, 2, name)
        if not isinstance(ops[1], Mem):
            raise AsmError("LDG: expected [address]")
        ugpr = global_addr(e, ops[1], name, m, 90, 32, 72, force_ugpr=pred is not None)
        e.set_opcode(0x981 if ugpr else 0x381)
        if ugpr:
            e.set_rev_pred_src(64, 67, pred or PT)
        e.set_pred_dst(81, None)
        e.set_dst(as_reg(ops[0], name), MEM_REGS[mt])
        mem = ops[1]
    else:
        want(ops, 2, name)
        if not isinstance(ops[0], Mem):
            raise AsmError("STG: expected [address], data")
        ugpr = global_addr(e, ops[0], name, m, 90, 64, 72)
        e.set_opcode(0x986 if ugpr else 0x386)
        e.set_reg_src(32, as_reg(ops[1], name), MEM_REGS[mt])
        mem = ops[0]
    m.done()
    e.field(73, 76, mt)
    e.field(84, 87, ev)
    e.field(40, 64, mem.off)
    e.wclass = 'var'


@op('LDS', 'LDL', 'STS', 'STL')
def _lds(e, name, m, ops):
    mt = _mem_size(m)
    m.done()
    want(ops, 2, name)
    e.rclass = 'dec'
    load = name[:2] == 'LD'
    mem = ops[1] if load else ops[0]
    if not isinstance(mem, Mem):
        raise AsmError(f"{name}: expected an [address] operand")
    shared = name[2] == 'S'
    stride = shared_addr(e, mem, name, 32 if load else 64, shared)
    if load:
        e.set_opcode(0x984 if shared else 0x983)
        e.set_dst(as_reg(ops[0], name), MEM_REGS[mt])
        if shared:
            e.bit(87, False)
    else:
        e.set_opcode(0x988 if shared else 0x987)
        e.set_reg_src(32, as_reg(ops[1], name), MEM_REGS[mt])
    if shared:
        e.field(78, 80, stride)
    else:
        e.field(84, 87, 1)
    e.field(73, 76, mt)
    e.field(40, 64, mem.off)
    e.wclass = 'var'


@op('LDC', 'ULDC')
def _ldc(e, name, m, ops):
    mt = _mem_size(m)
    mode = m.one({'IL': 1, 'IS': 2, 'ISL': 3}, 0, 'mode')
    m.done()
    want(ops, 2, name)
    cb = ops[1]
    if not isinstance(cb, CBuf) or cb.neg or cb.abs:
        raise AsmError(f"{name}: expected c[bank][offset]")
    if name == 'ULDC':
        if cb.reg is not None or mode:
            raise AsmError("ULDC takes a constant offset only")
        e.set_opcode(0xab9)
        e.set_udst(as_reg(ops[0], name, 'UR'))
        e.wclass = 'uldc'
    else:
        e.set_opcode(0xb82)
        e.set_dst(as_reg(ops[0], name), MEM_REGS[mt])
        e.rclass = 'dec'
        e.set_reg_src(24, cb.reg or RZ)
        e.field(78, 80, mode)
        e.wclass = 'var'
    if mt == 6:
        raise AsmError(f"{name}: no .128 on sm_75")
    if name == 'ULDC' and mt == 5:
        e.defs.append(('UR', ops[0].idx + 1))
    e.bit(91, False)
    e.field(54, 59, cb.idx)
    e.field(38, 54, cb.off)
    e.field(73, 76, mt)


def _atom_mods(m, name):
    aop = m.one(dict(ATOM_OP, CAS=-1), what='atomic op')
    at = m.one(ATOM_TYPE, 0, 'type')
    m.has('U32')
    if at in (3, 4, 6):
        m.has('FTZ')
        m.has('RN')
    return aop, at


@op('ATOMG', 'RED')
def _atomg(e, name, m, ops):
    aop, at = _atom_mods(m, name)
    ev = m.one(EVICT, 1, 'eviction priority')
    mem_order(e, m)
    e.rclass = 'dec'
    n = ATOM_REGS[at]
    if name == 'RED':
        if aop < 0 or aop == 8:
            raise AsmError("RED: no CAS/EXCH (use ATOMG)")
        want(ops, 2, name)
        mem = ops[0]
        if not isinstance(mem, Mem):
            raise AsmError("RED: expected [address], data")
        e.set_opcode(0x98e)
        global_addr(e, mem, name, m, 90, 64, 72, force_ugpr=True)
        e.field(87, 90, aop)
        e.set_reg_src(32, as_reg(ops[1], name), n)
        e.set_dst(None)
    else:
        pd = lead_preds(ops, 1)
        mem = ops[1] if len(ops) > 1 else None
        if not isinstance(mem, Mem):
            raise AsmError(f"ATOMG: expected [Pd,] Rd, [address], data{', data' if aop < 0 else ''}")
        e.set_dst(as_reg(ops[0], name), n)
        if aop < 0:
            want(ops, 4, name)
            if mem.ureg is not None:
                raise AsmError("ATOMG.CAS: no uniform address term")
            e.set_opcode(0x3a9)
            global_addr(e, mem, name, m, 72, 64, 72)
            e.set_reg_src(32, as_reg(ops[2], name), n)
            e.set_reg_src(64, as_reg(ops[3], name), n)
        else:
            want(ops, 3, name)
            ugpr = mem.ureg is not None
            e.set_opcode(0x9a8 if ugpr else 0x3a8)
            if ugpr:
                global_addr(e, mem, name, m, 70, 64, 72)
            else:
                global_addr(e, mem, name, m, 72, 64, 72)
            e.field(87, 91, aop)
            e.set_reg_src(32, as_reg(ops[2], name), n)
        e.set_pred_dst(81, pd[0] if pd else None)
    m.done()
    e.field(84, 87, ev)
    e.field(40, 64, mem.off)
    e.field(73, 76, at)
    e.wclass = 'var'


@op('ATOMS')
def _atoms(e, name, m, ops):
    aop, at = _atom_mods(m, name)
    m.done()
    e.rclass = 'dec'
    if at in (3, 4, 6) and aop != 0:
        raise AsmError("ATOMS: float types only with .ADD")
    n = ATOM_REGS[at]
    mem = ops[1] if len(ops) > 1 else None
    if not isinstance(mem, Mem):
        raise AsmError("ATOMS: expected Rd, [address], data")
    if aop < 0:
        want(ops, 4, name)
        if mem.ureg is not None:
            raise AsmError("ATOMS.CAS: no uniform address term")
        e.set_opcode(0x38d)
        e.set_reg_src(32, as_reg(ops[2], name), n)
        e.set_reg_src(64, as_reg(ops[3], name), n)
        e.set_reg(24, mem.reg)
        e.use(mem.reg)
    else:
        want(ops, 3, name)
        if n == 2 and aop != 8:
            raise AsmError("ATOMS: 64-bit only with .EXCH or .CAS")
        e.set_opcode(0x98c)
        shared_addr(e, mem, name, 64, True)
        e.set_reg_src(32, as_reg(ops[2], name), n)
        e.field(87, 91, aop)
    e.field(40, 64, mem.off)
    e.field(78, 80, mem.reg.stride)
    e.set_dst(as_reg(ops[0], name), n)
    e.field(73, 76, at)
    e.wclass = 'var'


@op('MEMBAR')
def _membar(e, name, m, ops):
    sc = m.has('SC')
    m.has('ALL')
    scope = m.one(SCOPE, what='scope')
    m.done()
    want(ops, 0, name)
    e.set_opcode(0x992)
    e.bit(72, False)
    e.field(76, 79, scope)
    e.bit(80, sc)
    e.wclass, e.flow, e.exec_lat = 'var', 'sync', 5


def _target(e, ops, name):
    if len(ops) != 1 or not isinstance(ops[-1], (Target, Imm)):
        raise AsmError(f"{name}: expected a branch target (label, '.', or byte address)")
    e.target = ops[-1]


@op('BRA')
def _bra(e, name, m, ops):
    m.done()
    want(ops, 2, name, 1)
    e.rclass = 'dec'
    e.set_opcode(0x947)
    e.bit(32, False)
    e.set_pred_src(87, 90, ops[0] if len(ops) == 2 else PT)
    _target(e, ops[-1:], name)
    e.target_field = (34, 82)
    e.wclass, e.flow = 'none', 'branch'


@op('EXIT')
def _exit(e, name, m, ops):
    m.done()
    want(ops, 0, name)
    e.set_opcode(0x94d)
    e.field(84, 86, 0)
    e.field(87, 90, 7)
    e.bit(90, False)
    e.wclass, e.flow, e.yld = 'none', 'exit', True


@op('BSSY')
def _bssy(e, name, m, ops):
    m.done()
    want(ops, 2, name)
    if not isinstance(ops[0], BarReg):
        raise AsmError("BSSY: expected Bn, target")
    e.set_opcode(0x945)
    e.field(16, 20, ops[0].idx)
    e.field(87, 90, 7)
    _target(e, ops[1:], name)
    e.target_field = (34, 64)
    e.wclass, e.flow, e.yld = 'none', 'sync', True


@op('BSYNC')
def _bsync(e, name, m, ops):
    m.done()
    want(ops, 1, name)
    if not isinstance(ops[0], BarReg):
        raise AsmError("BSYNC: expected Bn")
    e.set_opcode(0x941)
    e.field(16, 20, ops[0].idx)
    e.field(87, 90, 7)
    e.wclass, e.flow, e.yld = 'none', 'sync', True


@op('WARPSYNC')
def _warpsync(e, name, m, ops):
    m.done()
    want(ops, 1, name)
    e.alu(0x148, False, None, ops[0], None)
    e.set_pred_src(87, 90, PT)
    e.wclass, e.flow = 'none', 'sync'


@op('BAR')
def _bar(e, name, m, ops):
    if not m.has('SYNC'):
        raise AsmError("only BAR.SYNC is supported")
    m.has('DEFER_BLOCKING')
    m.done()
    if ops and as_imm(ops[0], name) != 0:
        raise AsmError("BAR.SYNC: only barrier 0 (all threads of the CTA) is supported")
    want(ops, 1, name, 0)
    e.set_opcode(0xb1d)
    e.wclass, e.flow, e.exec_lat, e.yld = 'var', 'sync', 5, True


@op('NOP')
def _nop(e, name, m, ops):
    m.done()
    want(ops, 0, name)
    e.set_opcode(0x918)
    e.wclass = 'none'


@op('VOTE')
def _vote(e, name, m, ops):
    v = m.one({'ALL': 0, 'ANY': 1, 'EQ': 2}, what='mode')
    m.done()
    rd = None if isinstance(ops[0], Pred) else as_reg(ops.pop(0), name)
    want(ops, 2, name)
    e.set_opcode(0x806)
    e.set_dst(rd)
    e.field(72, 74, v)
    e.set_pred_dst(81, as_pred(ops[0], name))
    e.set_pred_src(87, 90, as_pred(ops[1], name))


@op('SHFL')
def _shfl(e, name, m, ops):
    mode = m.one({'IDX': 0, 'UP': 1, 'DOWN': 2, 'BFLY': 3}, what='mode')
    m.done()
    want(ops, 5, name)
    e.rclass = 'dec'
    pd, rd, src, lane, c = ops
    lr = isinstance(lane, Reg)
    cr = isinstance(c, Reg)
    if lr and cr:
        e.set_opcode(0x389)
        e.set_reg_src(32, as_reg(lane, name))
        e.set_reg_src(64, c)
    elif lr:
        e.set_opcode(0x589)
        e.set_reg_src(32, as_reg(lane, name))
        e.field(40, 53, as_imm(c, name, 0, 0x1fff))
    elif cr:
        e.set_opcode(0x989)
        e.field(53, 58, as_imm(lane, name, 0, 31))
        e.set_reg_src(64, as_reg(c, name))
    else:
        e.set_opcode(0xf89)
        e.field(40, 53, as_imm(c, name, 0, 0x1fff))
        e.field(53, 58, as_imm(lane, name, 0, 31))
    e.set_dst(as_reg(rd, name))
    e.set_pred_dst(81, as_pred(pd, name))
    e.set_reg_src(24, as_reg(src, name))
    e.field(58, 60, mode)
    e.wclass = 'var'


@op('MATCH')
def _match(e, name, m, ops):
    any_ = m.one({'ANY': True, 'ALL': False}, what='mode')
    u64 = m.has('U64')
    m.done()
    pd = lead_preds(ops, 1)
    want(ops, 2, name)
    if any_ and pd:
        raise AsmError("MATCH.ANY has no predicate destination")
    e.rclass = 'dec'
    e.set_opcode(0x3a1)
    e.set_dst(as_reg(ops[0], name))
    e.set_reg_src(24, as_reg(ops[1], name), 2 if u64 else 1)
    e.bit(73, u64)
    e.bit(79, any_)
    e.set_pred_dst(81, pd[0] if pd else None)
    e.wclass = 'var'


@op('PLOP3')
def _plop3(e, name, m, ops):
    if not m.has('LUT'):
        raise AsmError("write PLOP3.LUT")
    m.done()
    want(ops, 7, name)
    pd, pq, a, b, c = (as_pred(x, name) for x in ops[:5])
    lut0 = as_imm(ops[5], name, 0, 255)
    lut1 = as_imm(ops[6], name, 0, 255)
    e.set_opcode(0x81c)
    e.set_pred_src(68, 71, c)
    e.set_pred_src(77, 80, b)
    e.set_pred_src(87, 90, a)
    e.field(16, 24, lut1)
    e.field(64, 67, lut0 & 7)
    e.field(72, 77, lut0 >> 3)
    e.set_pred_dst(81, pd)
    e.set_pred_dst(84, pq)


# --------------------------------------------------------------------------------------------------------------
# Source parsing

CTRL_RE = re.compile(r'\[B([0-5-]{6}):R([0-5-]):W([0-5-]):([Y-]):S(\d\d)\]', re.I)


class Line:
    def __init__(self, lineno, text):
        self.lineno, self.text = lineno, text
        self.labels = []
        self.ctrl = None
        self.pred = None
        self.name = None
        self.mods = []
        self.ops = []
        self.raw = None
        self.enc = None


def parse_source(text):
    lines = []
    pending_labels = []
    for no, raw in enumerate(text.splitlines(), 1):
        t = re.sub(r'(//|#).*', '', raw).strip()
        try:
            while True:
                m = re.match(r'([A-Za-z_.$][\w.$]*)\s*:(?!\S*\])', t)
                if not m:
                    break
                pending_labels.append((m.group(1), no))
                t = t[m.end():].strip()
            if not t:
                continue
            ln = Line(no, raw.strip())
            ln.labels = [l for l, _ in pending_labels]
            pending_labels = []
            m = CTRL_RE.match(t)
            if m:
                wait = sum(1 << i for i, ch in enumerate(m.group(1)) if ch != '-')
                for i, ch in enumerate(m.group(1)):
                    if ch not in ('-', str(i)):
                        raise AsmError(f"wait mask position {i} must be '{i}' or '-'")
                rd = None if m.group(2) == '-' else int(m.group(2))
                wr = None if m.group(3) == '-' else int(m.group(3))
                stall = int(m.group(5))
                if stall > 15:
                    raise AsmError("stall must be 0-15")
                ln.ctrl = [stall, m.group(4).upper() == 'Y', wr, rd, wait]
                t = t[m.end():].strip()
            elif t.startswith('['):
                raise AsmError("bad control prefix, expected [B------:R-:W-:Y:S00]")
            t = t.rstrip(';').strip()
            if t.lower().startswith('.raw'):
                words = t.split()[1:]
                if len(words) != 2:
                    raise AsmError(".raw takes two 64-bit words (lo hi)")
                ln.raw = parse_int(words[0]) | (parse_int(words[1]) << 64)
                lines.append(ln)
                continue
            m = re.match(r'@(!?)(U?P)(T|[0-6])\s+', t, re.I)
            if m:
                ln.pred = Pred(m.group(2).upper(), 7 if m.group(3).upper() == 'T' else int(m.group(3)),
                               m.group(1) == '!')
                if ln.pred.file != 'P':
                    raise AsmError("guard predicate must be P0-P6/PT")
                t = t[m.end():]
            m = re.match(r'([A-Za-z0-9_.]+)\s*(.*)', t)
            if not m:
                raise AsmError(f"cannot parse '{t}'")
            parts = m.group(1).split('.')
            ln.name, ln.mods = parts[0].upper(), parts[1:]
            ln.ops = [parse_operand(o) for o in split_operands(m.group(2))]
            lines.append(ln)
        except AsmError as ex:
            raise AsmError(f"line {no}: {ex}") from None
    if pending_labels:
        ln = Line(pending_labels[0][1], '')
        ln.labels = [l for l, _ in pending_labels]
        ln.name = None
        lines.append(ln)   # labels at the end of the file: address after the last instruction
    return lines


# --------------------------------------------------------------------------------------------------------------
# Automatic scheduling (stall counts, scoreboards, yield) from NAK's Turing latency classes

# GPR read-after-write latency in cycles: writer class -> reader class (sm75_instr_latencies.rs read_after_write;
# IMAD.WIDE results taken as the slower upper half).
RAW_GPR = {
    'alu': {'alu': 4, 'fma': 5, 'wideab': 5, 'widec': 5, 'dec': 6},
    'fma': {'alu': 5, 'fma': 4, 'wideab': 4, 'widec': 4, 'dec': 6},
    'wide': {'alu': 5, 'fma': 4, 'wideab': 6, 'widec': 2, 'dec': 6},
    'disp64': {'alu': 6, 'fma': 6, 'wideab': 6, 'widec': 6, 'dec': 6},
}
# Predicate RAW (pred_read_after_write): guard predicates and decoupled readers need 12 cycles.
RAW_PRED = {
    'alu': {'alu': 4, 'fma': 5, 'wideab': 5, 'widec': 5},
    'fma': {'alu': 5, 'fma': 4, 'wideab': 4, 'widec': 4},
}
UNIFORM_LAT = 6   # Udp -> vector reader (the slowest uniform case); ULDC is faster
NUM_SB = 6
MAX_STALL = 15


def raw_latency(wcls, reg, rcls):
    f = reg[0]
    if f in ('UR', 'UP'):
        return UNIFORM_LAT if f == 'UR' else 12
    if f == 'P':
        w = 'fma' if wcls in ('fma', 'wide') else 'alu'
        return RAW_PRED[w].get(rcls, 12)
    return RAW_GPR.get(wcls, RAW_GPR['disp64'])[rcls if rcls in RAW_GPR['alu'] else 'dec']


def schedule(insts, targets):
    """Assign stall/yield/scoreboards to every instruction (list of Line with .enc), conservatively:
    fixed-latency results are covered by stall counts, variable-latency ones by scoreboards (write scoreboard if
    the op has a destination, else a read scoreboard for its sources); all state is flushed at branch targets,
    branches and BAR/MEMBAR/BSYNC/WARPSYNC."""
    ready = {}            # reg -> (writer class, issue cycle) of a fixed-latency result
    sb_w = {}             # reg -> scoreboard of an in-flight variable-latency write
    sb_r = {}             # reg -> scoreboard of an in-flight variable-latency read
    sb_set_time = {}      # scoreboard -> issue cycle of its setter
    sb_order = []         # scoreboards in use, oldest first
    t_prev = None
    prev = None
    min_next = 0          # earliest issue time imposed by the previous instruction (exec latency)

    def retire(b):
        for d in (sb_w, sb_r):
            for r in [r for r, bb in d.items() if bb == b]:
                del d[r]
        if b in sb_order:
            sb_order.remove(b)

    for ln in insts:
        e = ln.enc
        wait = set()
        flush = ln.addr in targets or e.flow == 'branch' or (e.flow == 'sync' and ln.name != 'BSSY')
        earliest = 0 if t_prev is None else max(t_prev + 1, min_next)
        uses = list(e.uses)
        if ln.pred and ln.pred.idx != 7:
            uses.append((('P', ln.pred.idx), 'dec'))   # guard predicate
        if flush:
            wait |= set(sb_order)
            for reg, (wc, t_w) in ready.items():
                earliest = max(earliest, t_w + raw_latency(wc, reg, 'dec'))
            ready = {}
        for reg, rcls in uses:
            if reg in sb_w:
                wait.add(sb_w[reg])          # RAW on a variable-latency result
            if reg in ready:
                wc, t_w = ready[reg]
                earliest = max(earliest, t_w + raw_latency(wc, reg, rcls))
        for reg in e.defs:
            if reg in sb_w:
                wait.add(sb_w[reg])          # WAW
            if reg in sb_r:
                wait.add(sb_r[reg])          # WAR: an in-flight op still has to read it
        for b in wait:                       # a scoreboard is visible 2 cycles after its setter issues
            earliest = max(earliest, sb_set_time.get(b, -9) + 2)
            retire(b)
        wr = rd = None
        if e.wclass == 'var' and (e.defs or uses):
            free = [b for b in range(NUM_SB) if b not in sb_order and b not in wait]
            if not free:
                b = sb_order[0]
                wait.add(b)
                earliest = max(earliest, sb_set_time.get(b, -9) + 2)
                retire(b)
                free = [b]
            b = free[0]
            if e.defs:
                wr = b                       # covers the sources too (they are read before the write)
                for r in e.defs:
                    sb_w[r] = b
            else:
                rd = b
            for r, _ in uses:
                sb_r[r] = b
            sb_order.append(b)
        t = earliest
        if prev is not None:
            prev.ctrl[0] = max(prev.ctrl[0], min(MAX_STALL, t - t_prev))
            if t - t_prev > MAX_STALL:
                raise AsmError(f"line {ln.lineno}: needs a {t - t_prev}-cycle stall; insert a NOP")
        if wr is not None:
            sb_set_time[wr] = t
        if rd is not None:
            sb_set_time[rd] = t
        for r in e.defs:
            if e.wclass in ('alu', 'fma', 'wide', 'disp64', 'udp', 'uldc'):
                ready[r] = (e.wclass, t)
            else:
                ready.pop(r, None)
        e.ctrl = [1, e.yld, wr, rd, sum(1 << b for b in wait)]
        min_next = t + (e.exec_lat + 2 if e.exec_lat > 1 else 1)
        if e.flow in ('branch', 'exit', 'sync'):
            min_next = max(min_next, t + 5)
        prev, t_prev = e, t


# --------------------------------------------------------------------------------------------------------------
# Assembler driver


def assemble(text, sm=75):
    lines = parse_source(text)
    insts = [ln for ln in lines if ln.name or ln.raw is not None]
    explicit = [ln.ctrl is not None for ln in insts if ln.raw is None]
    auto = not any(explicit)
    if not auto and not all(explicit):
        bad = next(ln for ln in insts if ln.ctrl is None and ln.raw is None)
        raise AsmError(f"line {bad.lineno}: this file uses control prefixes, so every instruction needs one")
    if auto and any(ln.raw is not None for ln in insts):
        bad = next(ln for ln in insts if ln.raw is not None)
        raise AsmError(f"line {bad.lineno}: .raw needs explicit control prefixes on every instruction")
    targets = set()
    label_addrs = {}
    addr = 0
    for ln in lines:
        ln.addr = addr
        for l in ln.labels:
            if l in label_addrs:
                raise AsmError(f"line {ln.lineno}: duplicate label {l}")
            label_addrs[l] = addr
        if ln.name or ln.raw is not None:
            addr += 16
    for ln in insts:
        e = ln.enc = Enc(sm)
        e.target = None
        try:
            if ln.raw is not None:
                e.v = ln.raw
                continue
            f = OPS.get(ln.name)
            if f is None:
                raise AsmError(f"unknown instruction {ln.name}")
            f(e, ln.name, Mods(ln.mods, ln.name), list(ln.ops))
            if e.target is not None:
                tg = e.target
                if isinstance(tg, Imm):
                    dest = tg.value
                elif tg.text == '.':
                    dest = ln.addr
                elif tg.text in label_addrs:
                    dest = label_addrs[tg.text]
                else:
                    raise AsmError(f"unknown label {tg.text}")
                if dest % 16:
                    raise AsmError(f"branch target {dest:#x} is not 16-byte aligned")
                e.set_rel_offset(*e.target_field, (dest - ln.addr - 16) // 4)
                targets.add(dest)
            # guard predicate (set_pred)
            p = ln.pred or PT
            e.field(12, 15, p.idx)
            e.bit(15, p.neg)
        except AsmError as ex:
            raise AsmError(f"line {ln.lineno}: {ex}\n    {ln.text}") from None
    if auto:
        schedule(insts, targets)
    for ln in insts:
        e = ln.enc
        if ln.raw is not None and ln.ctrl is None:
            continue   # keeps its own control bits
        c = ln.ctrl if ln.ctrl is not None else e.ctrl
        e.set_instr_deps((c[0], c[1], c[2], c[3], c[4], e.reuse))
    return insts


def ctrl_str(v):
    stall = (v >> 105) & 0xf
    yld = (v >> 109) & 1
    wr = (v >> 110) & 7
    rd = (v >> 113) & 7
    wait = (v >> 116) & 0x3f
    b = ''.join(str(i) if wait >> i & 1 else '-' for i in range(6))
    return (f"[B{b}:R{'-' if rd == 7 else rd}:W{'-' if wr == 7 else wr}:{'Y' if yld else '-'}:S{stall:02d}]")


def words(insts):
    out = []
    for ln in insts:
        v = ln.enc.v
        out.append((v & (2**64 - 1), v >> 64))
    return out


# --------------------------------------------------------------------------------------------------------------
# Self-test: encodings that ran on the T2000 (HANDOFF.md 2026-11-08 16:15, cuobjdump of nvcc sm_75 code)

SELFTEST = [
    ("[B------:R-:W-:-:S08] MOV R1, c[0x0][0x28]", 0x00000a0000017a02, 0x000fd00000000f00),
    ("[B------:R-:W0:Y:S01] S2R R5, SR_TID.X", 0x0000000000057919, 0x000e220000002100),
    ("[B------:R-:W-:-:S05] MOV R2, 0x4", 0x0000000400027802, 0x000fca0000000f00),
    ("[B0-----:R-:W-:-:S05] IMAD.WIDE R2, R5, R2, c[0x0][0x160]", 0x0000580005027625, 0x001fca00078e0202),
    ("[B------:R-:W-:Y:S01] STG.E.SYS [R2], R5", 0x0000000502007386, 0x000fe2000010e900),
    ("[B------:R-:W-:Y:S05] EXIT", 0x000000000000794d, 0x000fea0003800000),
    ("[B------:R-:W-:-:S00] BRA .", 0xfffffff000007947, 0x000fc0000383ffff),
]

# nvcc sm_75 encodings of common instructions (cuobjdump output recalled from CUDA builds, not yet run on the
# T2000); they agree with the NAK field layouts bit for bit.
SELFTEST_NVCC = [
    ("[B------:R-:W-:-:S08] ISETP.GE.AND P0, PT, R0, c[0x0][0x168], PT", 0x00005a0000007a0c, 0x000fd00003f06270),
    ("[B------:R-:W2:Y:S01] LDG.E.SYS R0, [R2]", 0x0000000002007381, 0x000ea200001ee900),
    ("[B------:R-:W-:-:S04] LEA R2, P0, R0, c[0x0][0x160], 0x2", 0x0000580000027a11, 0x000fc800078010ff),
    ("[B------:R-:W-:-:S05] LEA.HI.X R3, R0, c[0x0][0x164], R3, 0x2, P0", 0x0000590000037a11, 0x000fca00000f1403),
    ("[B------:R-:W-:-:S05] IADD3 R0, R0, 0x1, RZ", 0x0000000100007810, 0x000fca0007ffe0ff),
    ("[B------:R-:W-:-:S08] IMAD.MOV.U32 R1, RZ, RZ, c[0x0][0x28]", 0x00000a00ff017624, 0x000fd000078e00ff),
]


def selftest():
    fails = 0
    for title, table in (("ran on the T2000:", SELFTEST), ("nvcc reference encodings:", SELFTEST_NVCC)):
        print(title)
        for src, lo, hi in table:
            (lo2, hi2), = words(assemble(src))
            ok = (lo2, hi2) == (lo, hi)
            fails += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {lo2:016x} {hi2:016x}  {src}")
            if not ok:
                print(f"     want {lo:016x} {hi:016x}  (diff lo {lo ^ lo2:#x} hi {hi ^ hi2:#x})")
    # the whole store kernel as one program (nvgsp kKernelStoreTid)
    prog = "\n".join(s for s, _, _ in SELFTEST[:5]) + "\n" + SELFTEST[5][0] + "\nend: " + \
        SELFTEST[6][0].replace('BRA .', 'BRA end')
    got = words(assemble(prog))
    want_ = [(lo, hi) for _, lo, hi in SELFTEST]
    ok = got == want_
    fails += not ok
    print(f"{'ok  ' if ok else 'FAIL'} 7-instruction store kernel assembles to nvgsp's kKernelStoreTid")
    # auto scheduling must give the same instruction bits apart from control
    auto = words(assemble(CTRL_RE.sub('', prog)))
    mask = (1 << 41) - 1
    ok = [(lo, hi & mask) for lo, hi in auto] == [(lo, hi & mask) for lo, hi in want_]
    fails += not ok
    print(f"{'ok  ' if ok else 'FAIL'} auto-scheduled store kernel: same operand bits, controls "
          + ' '.join(ctrl_str(hi << 64) for _, hi in auto))
    print("selftest:", "PASS" if not fails else f"{fails} FAILED")
    return 1 if fails else 0


def main():
    ap = argparse.ArgumentParser(description="Turing (sm_75) SASS assembler (encodings from Mesa NAK)")
    ap.add_argument('source', nargs='?', help="assembly source file ('-' = stdin)")
    ap.add_argument('-o', '--output', help="output file (.bin raw, or C header with -c)")
    ap.add_argument('-c', '--c-array', metavar='NAME', help="write a C uint64_t lo/hi array named NAME")
    ap.add_argument('-q', '--quiet', action='store_true', help="no listing")
    ap.add_argument('--selftest', action='store_true', help="check against the hardware-verified encodings")
    a = ap.parse_args()
    if a.selftest:
        return selftest()
    if not a.source:
        ap.error("need a source file or --selftest")
    text = sys.stdin.read() if a.source == '-' else open(a.source).read()
    try:
        insts = assemble(text)
    except AsmError as ex:
        print(f"{a.source}: {ex}", file=sys.stderr)
        return 1
    ws = words(insts)
    if not a.quiet and not (a.output is None and a.c_array):
        for ln, (lo, hi) in zip(insts, ws):
            print(f"/*{ln.addr:04x}*/ {lo:016x} {hi:016x}  {ctrl_str(hi << 64)}  "
                  f"{re.sub(CTRL_RE, '', ln.text).strip()}")
    if a.c_array:
        src = a.source if a.source != '-' else 'stdin'
        out = [f"// Generated by tools/sass.py from {src}; do not edit.",
               f"static const uint64_t {a.c_array}[] = {{"]
        for ln, (lo, hi) in zip(insts, ws):
            text = re.sub(CTRL_RE, '', ln.text).strip().rstrip(';').strip()
            out.append(f"  0x{lo:016x}ULL, 0x{hi:016x}ULL,  // {ctrl_str(hi << 64)} {text}")
        out.append("};")
        data = "\n".join(out) + "\n"
        if a.output:
            open(a.output, 'w').write(data)
        else:
            sys.stdout.write(data)
    elif a.output:
        with open(a.output, 'wb') as f:
            for lo, hi in ws:
                f.write(struct.pack('<QQ', lo, hi))
    return 0


if __name__ == '__main__':
    sys.exit(main())
