// waitloop.s: replaces decode_pending's busy-wait for the NVDEC completion semaphore in libnvdec_h264_t2d.dylib, in
// place (0x7794 .. 0x77f2, 94 bytes; make_t2d_fast.py copies the bytes before Lexit). Registers as the original loop
// left them: r14 = the semaphore, r15d = the value it waits for, rbx = the channel's error notifier (status at +0xe),
// r12 = a 16-byte scratch buffer (-0xa0(%rbp), the original's timespec). Leaves when the semaphore reached the value
// (signed compare, as the original), the error status is set, or 2^33 TSC ticks passed (3.2 s at the P15's 2.712 GHz;
// the original gave up after 2 s); the original code at 0x77f2 then tells done, channel error and timeout apart.
// Between polls it sleeps 50 us, as libnvdec_hevc.dylib does: select(0, NULL, NULL, NULL, {0, 50}) made as a system
// call (BSD 93), because the library imports no sleep function. The system call changes rax, rcx, rdx and r11 only
// (r8 and r9 measured unchanged over 1000 calls); r9 keeps the start time.
    .text
    .globl _waitloop
_waitloop:
    rdtsc
    shlq    $32, %rdx
    orq     %rdx, %rax
    movq    %rax, %r9
Lpoll:
    movl    (%r14), %eax
    cmpl    %r15d, %eax
    jns     Lexit
    cmpw    $0, 0xe(%rbx)
    jne     Lexit
    rdtsc
    shlq    $32, %rdx
    orq     %rdx, %rax
    subq    %r9, %rax
    shrq    $33, %rax
    jnz     Lexit
    movq    $0, (%r12)
    movq    $50, 8(%r12)
    movl    $0x200005d, %eax
    xorl    %edi, %edi
    xorl    %esi, %esi
    xorl    %edx, %edx
    xorl    %r10d, %r10d
    movq    %r12, %r8
    syscall
    jmp     Lpoll
    .fill   0x5e - (. - _waitloop), 1, 0xcc
Lexit:
