// out[i] = i for the global thread index i = ctaid.x * ntid.x + tid.x < n; threads with i >= n exit.
// Params (constant bank 0): 0x160 out (u64), 0x168 n (u32). ntid.x = c[0x0][0x0] (filled by the driver).
// Exercises multi-CTA grids and blocks of up to 1024 threads.
    S2R R0, SR_TID.X
    S2R R1, SR_CTAID.X
    IMAD R0, R1, c[0x0][0x0], R0                        // i
    ISETP.GE.U32.AND P0, PT, R0, c[0x0][0x168], PT
@P0 EXIT
    LEA R2, P0, R0, c[0x0][0x160], 0x2
    LEA.HI.X R3, R0, c[0x0][0x164], RZ, 0x2, P0
    STG.E.SYS [R2.64], R0
    EXIT
end:
    BRA end
