// store_tid.s without control prefixes: sass.py chooses stalls and scoreboards itself.
// Same result expected: out[tid.x] = tid.x for 32 threads.
    S2R R5, SR_TID.X
    MOV R2, 0x4
    IMAD.WIDE R2, R5, R2, c[0x0][0x160]
    STG.E.SYS [R2.64], R5                   // same memory semantics as store_tid.s
    EXIT
end:
    BRA end
