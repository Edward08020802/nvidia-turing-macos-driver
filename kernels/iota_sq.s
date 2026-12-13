// out[i] = i * i + 7 for i = tid.x < n; threads with i >= n exit early and write nothing.
// Params (constant bank 0): 0x160 out (u64), 0x168 n (u32). Auto-scheduled.
// Exercises ISETP + predicated EXIT (divergent exit), IMAD with an immediate, LEA/LEA.HI.X addressing.
    S2R R0, SR_TID.X
    ISETP.GE.U32.AND P0, PT, R0, c[0x0][0x168], PT
@P0 EXIT
    IMAD R3, R0, R0, 0x7
    LEA R4, P0, R0, c[0x0][0x160], 0x2                  // low half of out + i * 4, carry in P0
    LEA.HI.X R5, R0, c[0x0][0x164], RZ, 0x2, P0         // high half (i is unsigned: high bits RZ)
    STG.E.SYS [R4.64], R3
    EXIT
end:
    BRA end
