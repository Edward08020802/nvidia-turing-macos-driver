// y[i] = a * x[i] + y[i] (one fused FFMA, round-to-nearest) for i = ctaid.x * ntid.x + tid.x < n.
// Params: 0x160 x (u64), 0x168 y (u64), 0x170 a (f32), 0x174 n (u32).
    S2R R0, SR_TID.X
    S2R R1, SR_CTAID.X
    IMAD R0, R1, c[0x0][0x0], R0
    ISETP.GE.U32.AND P0, PT, R0, c[0x0][0x174], PT
@P0 EXIT
    LEA R2, P0, R0, c[0x0][0x160], 0x2
    LEA.HI.X R3, R0, c[0x0][0x164], RZ, 0x2, P0
    LEA R4, P0, R0, c[0x0][0x168], 0x2
    LEA.HI.X R5, R0, c[0x0][0x16c], RZ, 0x2, P0
    LDG.E.SYS R6, [R2.64]
    LDG.E.SYS R7, [R4.64]
    FFMA R7, R6, c[0x0][0x170], R7
    STG.E.SYS [R4.64], R7
    EXIT
end:
    BRA end
