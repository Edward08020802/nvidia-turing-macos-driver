// out[tid.x] = tid.x; out = c[0x0][0x160] (u64). Ran on the T2000 on 2026-11-08 (p15/gsp/attach-compute5.txt).
// Explicit controls as nvcc emits them; bit-identical to the hand-encoded words it replaced in nvgsp.c.
[B------:R-:W-:-:S08]   MOV R1, c[0x0][0x28]                    // stack pointer (unused)
[B------:R-:W0:Y:S01]   S2R R5, SR_TID.X
[B------:R-:W-:-:S05]   MOV R2, 0x4                             // nvcc uses HFMA2.MMA here; MOV is simpler
[B0-----:R-:W-:-:S05]   IMAD.WIDE R2, R5, R2, c[0x0][0x160]     // R2:R3 = out + tid * 4
[B------:R-:W-:Y:S01]   STG.E.SYS [R2], R5
[B------:R-:W-:Y:S05]   EXIT
end:
[B------:R-:W-:-:S00]   BRA end
