// emitpatch.s: two changes to emit_picture in libnvdec_h264_t2d.dylib (placed by make_t2d_fast.py; the targets
// _at_1647 / _at_17d0 / _emit_untile are resolved there). Together they make emit_picture untile the decoded surface
// straight into VideoToolbox's pixel buffer instead of into a malloc'd staging copy that it then memcpy'd row by row.
    .text
    .globl _emit_skip, _emit_call

// At 0x15c1, right after nvd264_geometry succeeded: skip (re)allocating the staging copies and untiling into them;
// carry on at 0x1647, where emit_picture takes a pixel buffer from the pool, locks it and clamps the size.
_emit_skip:
    jmp     _at_1647

// At 0x1718, where the two memcpy loops began. The original left: rbx / r12 = the pixel buffer's luma / chroma base,
// -0x88(%rbp) / -0x70(%rbp) = their bytes per row, r15d / r14d = the width / height to copy (visible size clamped to
// the pixel buffer), r13 = the decoder session (its +0x40 = the nvd264 state), -0x80(%rbp) = the picture record whose
// first int is the decoded surface; (%rsp) is the outgoing stack argument slot it used for nvd264_detile.
// emit_untile(state, surface, luma, luma bpr, chroma, chroma bpr, height << 32 | width); then r14 = the session, which
// is what the code at 0x17d0 (unlock, emit, count) expects there.
_emit_call:
    movq    0x40(%r13), %rdi
    movq    -0x80(%rbp), %rax
    movl    (%rax), %esi
    movq    %rbx, %rdx
    movq    -0x88(%rbp), %rcx
    movq    %r12, %r8
    movq    -0x70(%rbp), %r9
    movl    %r14d, %eax
    shlq    $32, %rax
    movl    %r15d, %r10d
    orq     %r10, %rax
    movq    %rax, (%rsp)
    callq   _emit_untile
    movq    %r13, %r14
    jmp     _at_17d0
