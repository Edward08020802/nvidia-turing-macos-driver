// Global atomics on counters in VRAM: cnt[0] += 1, cnt[1] += gid (RED), ticket = atomicAdd(&cnt[2], 1) (ATOMG),
// tickets[gid] = ticket. Expected: cnt = {N, N*(N-1)/2, N}, tickets = a permutation of 0..N-1.
// Params: 0x160 cnt (u64, VRAM), 0x168 tickets (u64).
    S2R R0, SR_TID.X
    S2R R1, SR_CTAID.X
    IMAD R0, R1, c[0x0][0x0], R0                        // gid
    MOV R2, c[0x0][0x160]
    MOV R3, c[0x0][0x164]
    MOV R4, 0x1
    RED.E.ADD.STRONG.GPU [R2.64], R4
    RED.E.ADD.STRONG.GPU [R2.64+0x4], R0
    ATOMG.E.ADD.STRONG.GPU PT, R5, [R2.64+0x8], R4
    LEA R6, P0, R0, c[0x0][0x168], 0x2
    LEA.HI.X R7, R0, c[0x0][0x16c], RZ, 0x2, P0
    STG.E.SYS [R6.64], R5
    EXIT
end:
    BRA end
