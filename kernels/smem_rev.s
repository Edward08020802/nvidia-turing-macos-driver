// Shared memory + CTA barrier: smem[tid] = tid; BAR.SYNC; out[gid] = ctaid << 16 | smem[ntid - 1 - tid].
// Params: 0x160 out (u64). Launch with shared memory >= 4 * ntid.x bytes and one barrier.
    S2R R0, SR_TID.X
    S2R R1, SR_CTAID.X
    SHF.L.U32 R2, R0, 0x2, RZ                           // tid * 4
    STS [R2], R0
    BAR.SYNC 0x0
    IADD3 R3, R0, 0x1, RZ
    IADD3 R3, -R3, c[0x0][0x0], RZ                      // ntid - 1 - tid
    SHF.L.U32 R3, R3, 0x2, RZ
    LDS R4, [R3]
    SHF.L.U32 R5, R1, 0x10, RZ
    LOP3.LUT R4, R4, R5, RZ, 0xfc, !PT                  // smem value | ctaid << 16
    IMAD R6, R1, c[0x0][0x0], R0                        // gid
    LEA R8, P0, R6, c[0x0][0x160], 0x2
    LEA.HI.X R9, R6, c[0x0][0x164], RZ, 0x2, P0
    STG.E.SYS [R8.64], R4
    EXIT
end:
    BRA end
