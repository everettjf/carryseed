// SPDX-License-Identifier: GPL-3.0-or-later
// For tests/host/fastanswertest.c: enters idroid_fast_svc_entry as a rewritten svc site does
// (x17 = the ThreadHost, the guest's x15, x16 and pc in it), with known x0..x2 and NZCV, and
// gives back x0, x1, x15, x16, NZCV, x2 and x17 as the guest finds them.

    .text
    .globl call_fast
    .type call_fast, %function
// void call_fast(void* th, uint64_t x16, uint64_t nzcv, uint64_t* out)
call_fast:
    stp x29, x30, [sp, #-112]!
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    mrs x9, tpidr_el0
    str x9, [sp, #96]
    str x3, [sp, #104]
    mov x29, sp
    mov x17, x0
    movz x9, #0x1515
    str x9, [x17, #64]
    str x1, [x17, #72]
    adr x9, 1f
    str x9, [x17, #1048]
    msr nzcv, x2
    movz x0, #0xaaaa
    movz x1, #0xbbbb
    mov x15, #0x77
    mov x16, #0x66
    movz x2, #0x2222
    b idroid_fast_svc_entry
1:
    mrs x9, nzcv
    ldr x10, [sp, #104]
    stp x0, x1, [x10]
    stp x15, x16, [x10, #16]
    str x9, [x10, #32]
    str x2, [x10, #40]
    str x17, [x10, #48]
    ldr x9, [sp, #96]
    msr tpidr_el0, x9
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #112
    ret
    .size call_fast, .-call_fast
    .section .note.GNU-stack,"",%progbits
