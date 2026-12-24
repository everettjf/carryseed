// SPDX-License-Identifier: GPL-3.0-or-later

// Entering guest code and coming back on a signal or fast userspace svc trampoline.
//
// A guest thread is a host thread that has jumped into guest code. Rewritten `svc #0x80`
// sites in libsystem_kernel and dyld jump directly to idroid_fast_svc_entry in userspace
// (no seccomp/SIGSYS round-trip); any remaining `svc` or fault comes back through
// idroid_signal_entry on the alternate stack. Two registers differ between the worlds:
//   x18        guest: its thread pointer (Apple leaves x18 to the platform)
//              host: Android's shadow call stack
//   TPIDR_EL0  guest: ThreadHost* (guest `mrs xN, tpidr_el0` reads are rewritten to 0)
//              host: bionic's TLS
// The host values live in the ThreadHost block at the base of the alternate stack.

    .text
    .p2align 2

#define TH_MAGIC    0
#define TH_X18      8
#define TH_HOST_TID 40
#define TH_TPIDR    48
#define TH_TMP15        64
#define TH_TMP16        72
#define TH_PENDING_SIGS 80
#define TH_SIGMASK      84
#define TH_SUSPEND      88
#define TH_FAST_Q       96
#define TH_FAST_UC      608
#define TH_FAST_MC      (TH_FAST_UC + 176)
#define MC_REGS     8
#define MC_SP       256
#define MC_PC       264
#define MC_PSTATE   272

// What the BSD answers below read: proc.cpp's Proc of this process (g_fast_proc) and its Cred
// (both static_asserted there).
#define PROC_PID    4
#define PROC_PPID   8
#define PROC_CRED   628
#define CRED_RUID   0
#define CRED_EUID   4
#define CRED_RGID   12
#define CRED_EGID   16
// BSD calls below this number are looked up in .Lfast_bsd_kind.
#define FAST_BSD_CALLS 373
// The kinds of answer (.Lfast_jump).
#define FAST_ZERO 1
#define FAST_GETPID 2
#define FAST_GETPPID 3
#define FAST_GETUID 4
#define FAST_GETEUID 5
#define FAST_GETGID 6
#define FAST_GETEGID 7
#define FAST_THREAD_SELFID 8
#define FAST_TASK_SELF 9
#define FAST_HOST_SELF 10

// void idroid_enter_guest_regs(const uint64_t regs[11])  x0..x7, sp, pc, x18
    .globl idroid_enter_guest_regs
    .type idroid_enter_guest_regs, %function
idroid_enter_guest_regs:
    mov x19, x0                         // preserve regs pointer across helper (noreturn)
    bl  idroid_thread_host_for_enter    // x0 = ThreadHost* for this thread
    msr tpidr_el0, x0                   // guest TPIDR_EL0 = ThreadHost*
    mov x17, x19
    ldr x16, [x17, #72]                 // pc
    ldr x9, [x17, #64]                  // sp
    mov sp, x9
    ldr x18, [x17, #80]
    ldp x0, x1, [x17, #0]
    ldp x2, x3, [x17, #16]
    ldp x4, x5, [x17, #32]
    ldp x6, x7, [x17, #48]
    mov x8, #0
    mov x9, #0
    mov x10, #0
    mov x11, #0
    mov x12, #0
    mov x13, #0
    mov x14, #0
    mov x15, #0
    mov x17, #0
    mov x19, #0
    mov x20, #0
    mov x21, #0
    mov x22, #0
    mov x23, #0
    mov x24, #0
    mov x25, #0
    mov x26, #0
    mov x27, #0
    mov x28, #0
    mov x29, #0
    mov x30, #0
    br x16
    .size idroid_enter_guest_regs, .-idroid_enter_guest_regs

// Userspace fast-svc entry reached from rewritten `svc #0x80` trampolines.
// On entry:
//   x17 = ThreadHost* th
//   [x17, #TH_TMP15] = guest x15
//   [x17, #TH_TMP16] = guest x16 (Darwin syscall number)
//   [x17, #TH_FAST_MC + MC_PC] = return PC (site + 4)
//   all other GPRs, sp, nzcv, q0..q31 = guest values.
    .globl idroid_fast_svc_entry
    .type idroid_fast_svc_entry, %function
idroid_fast_svc_entry:
    // Zero-context-save answers to calls that only read state, with what the slow path answers:
    //   Mach: mach_absolute_time (-3), mach_continuous_time (-4), task_self_trap (-28),
    //         host_self_trap (-29)
    //   BSD:  the calls .Lfast_bsd_kind names (ids, credentials, kdebug_trace)
    // Preserves TPIDR_EL0, SP, Q0..Q31, NZCV (but for a BSD call's carry, cleared as for any
    // success), and all GPRs except the results (x0, and x1 for BSD) and x17 (trampoline scratch).
    ldr  x16, [x17, #TH_TMP16]
    // The time traps' number may be in w16 alone (trap.cpp).
    add  w15, w16, #3
    cbz  w15, .Lfast_time
    add  w15, w16, #4
    cbz  w15, .Lfast_time
    add  x15, x16, #28
    cbnz x15, 1f
    mov  w16, #FAST_TASK_SELF
    b    .Lfast_answer
1:  add  x15, x16, #29
    cbnz x15, 2f
    mov  w16, #FAST_HOST_SELF
    b    .Lfast_answer
    // A BSD call: its kind from the table, 0 for one not answered here. The bounds are checked
    // by sign, as a compare would change the guest's flags.
2:  tbnz x16, #63, .Lfast_svc_slow
    sub  x15, x16, #FAST_BSD_CALLS
    tbz  x15, #63, .Lfast_svc_slow
    adrp x15, .Lfast_bsd_kind
    add  x15, x15, :lo12:.Lfast_bsd_kind
    ldrb w16, [x15, x16]
    cbz  w16, .Lfast_svc_slow
.Lfast_answer:
    // w16: the kind. Not while each call is to be logged or probes count calls (commpage.cpp),
    // nor with a suspend, a child to reap or a signal pending (blocked or not): what the clock
    // path below checks, with the one register free here.
    adrp x15, g_fast_answers
    ldrb w15, [x15, :lo12:g_fast_answers]
    cbz  w15, .Lfast_svc_slow
    ldr  w15, [x17, #TH_SUSPEND]
    cbnz w15, .Lfast_svc_slow
    adrp x15, g_need_reap_children
    ldrb w15, [x15, :lo12:g_need_reap_children]
    cbnz w15, .Lfast_svc_slow
    adrp x15, g_sigchld_autoreap
    ldrb w15, [x15, :lo12:g_sigchld_autoreap]
    cbnz w15, .Lfast_svc_slow
    ldr  w15, [x17, #TH_PENDING_SIGS]
    cbnz w15, .Lfast_svc_slow
    adrp x15, g_pending_guest_sigs
    ldr  w15, [x15, :lo12:g_pending_guest_sigs]
    cbnz w15, .Lfast_svc_slow
    adr  x15, .Lfast_jump
    add  x15, x15, x16, lsl #2
    br   x15
.Lfast_jump:                            // one branch per kind
    b    .Lfast_svc_slow
    b    .Lfast_zero
    b    .Lfast_getpid
    b    .Lfast_getppid
    b    .Lfast_getuid
    b    .Lfast_geteuid
    b    .Lfast_getgid
    b    .Lfast_getegid
    b    .Lfast_thread_selfid
    b    .Lfast_task_self
    b    .Lfast_host_self

.Lfast_task_self:
    mov  x0, #0x103                     // ipc::kTaskName (static_assert in mach.cpp)
    b    .Lfast_mach_ret
.Lfast_host_self:
    mov  x0, #0x203                     // ipc::kHostName
.Lfast_mach_ret:
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17

.Lfast_zero:                            // kdebug_trace*
    mov  x15, #0
    b    .Lfast_bsd_ret
.Lfast_thread_selfid:                   // the host thread id, gettid()
    ldr  w15, [x17, #TH_HOST_TID]
    cbz  w15, .Lfast_svc_slow
    b    .Lfast_bsd_ret
.Lfast_getpid:
    mov  w16, #PROC_PID
    b    .Lfast_proc_word
.Lfast_getppid:
    mov  w16, #PROC_PPID
    b    .Lfast_proc_word
.Lfast_getuid:
    mov  w16, #(PROC_CRED + CRED_RUID)
    b    .Lfast_cred
.Lfast_geteuid:
    mov  w16, #(PROC_CRED + CRED_EUID)
    b    .Lfast_cred
.Lfast_getgid:
    mov  w16, #(PROC_CRED + CRED_RGID)
    b    .Lfast_cred
.Lfast_getegid:
    mov  w16, #(PROC_CRED + CRED_EGID)
.Lfast_cred:
    // A thread that took on another identity (settid) answers with that one: the slow path.
    adrp x15, g_fast_cred_assumed
    ldrb w15, [x15, :lo12:g_fast_cred_assumed]
    cbnz w15, .Lfast_svc_slow
.Lfast_proc_word:                       // x16: the offset in this process's Proc
    adrp x15, g_fast_proc
    ldr  x15, [x15, :lo12:g_fast_proc]
    cbz  x15, .Lfast_svc_slow
    ldr  w15, [x15, x16]
.Lfast_bsd_ret:                         // x15: the answer
    mov  x0, x15
    mov  x1, #0
    mrs  x16, nzcv
    bic  x16, x16, #(1 << 29)           // carry clear: success
    msr  nzcv, x16
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17

.Lfast_time:
    // Bail to the slow path (preserving guest x0 and NZCV) if thread suspend, child
    // auto-reap, or any unmasked guest signal is pending, so tight clock loops cannot
    // defer signal delivery or suspend. Auto-reap is checked as call_leave() does: with
    // SIGCHLD ignored, a later child exit only sets the process's child_exited flag, so
    // the slow path must run whenever auto-reaping is on.
    ldr  w15, [x17, #TH_SUSPEND]
    cbnz w15, .Lfast_svc_slow
    adrp x15, g_need_reap_children
    ldrb w15, [x15, :lo12:g_need_reap_children]
    cbnz w15, .Lfast_svc_slow
    adrp x15, g_sigchld_autoreap
    ldrb w15, [x15, :lo12:g_sigchld_autoreap]
    cbnz w15, .Lfast_svc_slow
    ldr  w15, [x17, #TH_PENDING_SIGS]
    adrp x16, g_pending_guest_sigs
    ldr  w16, [x16, :lo12:g_pending_guest_sigs]
    orr  w15, w15, w16
    cbz  w15, .Lfast_time_no_sig
    ldr  w16, [x17, #TH_SIGMASK]
    bic  w15, w15, w16
    cbnz w15, .Lfast_svc_slow
.Lfast_time_no_sig:
    adrp x15, g_fast_time_mode
    ldr  w15, [x15, :lo12:g_fast_time_mode]
    cbz  w15, .Lfast_svc_slow
    isb
    mrs  x0, cntvct_el0
    adrp x16, g_fast_time_boot_cnt
    ldr  x16, [x16, :lo12:g_fast_time_boot_cnt]
    sub  x0, x0, x16
    sub  w15, w15, #1
    cbz  w15, .Lfast_time_add_base
    add  x0, x0, x0, lsr #2
.Lfast_time_add_base:
    movz x15, #0x3600
    movk x15, #0x016e, lsl #16
    add  x0, x0, x15
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17

.Lfast_svc_slow:
    add x16, x17, #TH_FAST_MC           // x16 = &th->fast_uc.uc_mcontext
    stp x0,  x1,  [x16, #MC_REGS + 0*8]
    stp x2,  x3,  [x16, #MC_REGS + 2*8]
    stp x4,  x5,  [x16, #MC_REGS + 4*8]
    stp x6,  x7,  [x16, #MC_REGS + 6*8]
    stp x8,  x9,  [x16, #MC_REGS + 8*8]
    stp x10, x11, [x16, #MC_REGS + 10*8]
    stp x12, x13, [x16, #MC_REGS + 12*8]
    ldr x0,  [x17, #TH_TMP15]
    stp x14, x0,  [x16, #MC_REGS + 14*8]
    ldr x0,  [x17, #TH_TMP16]
    stp x0,  xzr, [x16, #MC_REGS + 16*8]
    stp x18, x19, [x16, #MC_REGS + 18*8]
    stp x20, x21, [x16, #MC_REGS + 20*8]
    stp x22, x23, [x16, #MC_REGS + 22*8]
    stp x24, x25, [x16, #MC_REGS + 24*8]
    stp x26, x27, [x16, #MC_REGS + 26*8]
    stp x28, x29, [x16, #MC_REGS + 28*8]
    mov x0,  sp
    stp x30, x0,  [x16, #MC_REGS + 30*8] // regs[30] = lr, mcontext.sp = guest sp
    mrs x0,  nzcv
    str x0,  [x16, #MC_PSTATE]

    // Preserve guest SIMD/FP q0..q31 (outside sigaltstack).
    add x1,  x17, #TH_FAST_Q
    stp q0,  q1,  [x1, #0*32]
    stp q2,  q3,  [x1, #1*32]
    stp q4,  q5,  [x1, #2*32]
    stp q6,  q7,  [x1, #3*32]
    stp q8,  q9,  [x1, #4*32]
    stp q10, q11, [x1, #5*32]
    stp q12, q13, [x1, #6*32]
    stp q14, q15, [x1, #7*32]
    stp q16, q17, [x1, #8*32]
    stp q18, q19, [x1, #9*32]
    stp q20, q21, [x1, #10*32]
    stp q22, q23, [x1, #11*32]
    stp q24, q25, [x1, #12*32]
    stp q26, q27, [x1, #13*32]
    stp q28, q29, [x1, #14*32]
    stp q30, q31, [x1, #15*32]

    // Switch to host stack (strictly inside [th + 8KiB, th + 256KiB) so current_thread()
    // and sigaltstack both recognize it), host shadow call stack (x18), and bionic TLS.
    add x0,  x17, #0x40, lsl #12        // th + 0x40000
    sub sp,  x0,  #32                   // th + 0x3ffe0 (16-byte aligned)
    mov x29, #0
    ldr x18, [x17, #TH_X18]
    ldr x0,  [x17, #TH_TPIDR]
    msr tpidr_el0, x0

    mov x0,  x17                        // arg0: ThreadHost* th
    add x1,  x17, #TH_FAST_UC           // arg1: ucontext_t* uc
    bl  idroid_fast_svc_dispatch

    // Back from dispatch (works across fork and workqueue restart()).
    mov x17, sp
    and x17, x17, #~(0x40000 - 1)       // x17 = ThreadHost* th
    msr tpidr_el0, x17                  // restore guest TPIDR_EL0 = th

    add x1,  x17, #TH_FAST_Q
    ldp q0,  q1,  [x1, #0*32]
    ldp q2,  q3,  [x1, #1*32]
    ldp q4,  q5,  [x1, #2*32]
    ldp q6,  q7,  [x1, #3*32]
    ldp q8,  q9,  [x1, #4*32]
    ldp q10, q11, [x1, #5*32]
    ldp q12, q13, [x1, #6*32]
    ldp q14, q15, [x1, #7*32]
    ldp q16, q17, [x1, #8*32]
    ldp q18, q19, [x1, #9*32]
    ldp q20, q21, [x1, #10*32]
    ldp q22, q23, [x1, #11*32]
    ldp q24, q25, [x1, #12*32]
    ldp q26, q27, [x1, #13*32]
    ldp q28, q29, [x1, #14*32]
    ldp q30, q31, [x1, #15*32]

    add x16, x17, #TH_FAST_MC           // x16 = &th->fast_uc.uc_mcontext (below sigaltstack)
    ldr x0,  [x16, #MC_PSTATE]
    msr nzcv, x0
    ldp x0,  x1,  [x16, #MC_REGS + 0*8]
    ldp x2,  x3,  [x16, #MC_REGS + 2*8]
    ldp x4,  x5,  [x16, #MC_REGS + 4*8]
    ldp x6,  x7,  [x16, #MC_REGS + 6*8]
    ldp x8,  x9,  [x16, #MC_REGS + 8*8]
    ldp x10, x11, [x16, #MC_REGS + 10*8]
    ldp x12, x13, [x16, #MC_REGS + 12*8]
    ldp x14, x15, [x16, #MC_REGS + 14*8]
    ldp x18, x19, [x16, #MC_REGS + 18*8]
    ldp x20, x21, [x16, #MC_REGS + 20*8]
    ldp x22, x23, [x16, #MC_REGS + 22*8]
    ldp x24, x25, [x16, #MC_REGS + 24*8]
    ldp x26, x27, [x16, #MC_REGS + 26*8]
    ldp x28, x29, [x16, #MC_REGS + 28*8]
    ldp x30, x17, [x16, #MC_REGS + 30*8] // x30 = guest lr, x17 = guest sp
    mov sp,  x17
    ldr x17, [x16, #MC_PC]              // x17 = return PC (or workqueue restart PC)
    ldr x16, [x16, #MC_REGS + 16*8]     // restore guest x16
    br  x17
    .size idroid_fast_svc_entry, .-idroid_fast_svc_entry

// void idroid_signal_entry(int sig, siginfo_t*, void* ucontext)  (SA_SIGINFO|SA_ONSTACK)
// lr is the kernel's restorer (rt_sigreturn); it runs with whatever TPIDR_EL0 we
// restore here, which it does not use.
    .globl idroid_signal_entry
    .type idroid_signal_entry, %function
idroid_signal_entry:
    mrs x10, tpidr_el0                  // the interrupted world's value
    stp x29, x30, [sp, #-32]!
    str x10, [sp, #16]
    mov x29, sp
    mov x9, sp
    and x9, x9, #~(0x40000 - 1)         // ThreadHost at the 256 KiB-aligned stack base
    ldr x10, [x9, #TH_MAGIC]
    movz x11, #0x4944
    movk x11, #0x524f, lsl #16
    cmp x10, x11
    b.ne 1f
    ldr x18, [x9, #TH_X18]
    ldr x10, [x9, #TH_TPIDR]
    msr tpidr_el0, x10
1:  bl idroid_signal_dispatch
    ldr x10, [sp, #16]
    msr tpidr_el0, x10                  // back to the interrupted world's value
    ldp x29, x30, [sp], #32
    ret
    .size idroid_signal_entry, .-idroid_signal_entry

// A port name is a single guest word. Give a plain store the same fault
// recovery as compare-exchange, avoiding a process_vm_writev per name.
    .globl idroid_guest_word_fault_lo
    .globl idroid_guest_word_fault_hi
    .globl idroid_guest_word_recover
    .globl idroid_guest_store32
idroid_guest_word_fault_lo:
// int idroid_guest_can_read(const void* p), int idroid_guest_can_write(const void* p): 0 where
// the byte could be read (written), -1 where that faults. The write adds nothing, in one access,
// so that another thread's store is not lost.
    .globl idroid_guest_can_read
    .type idroid_guest_can_read, %function
idroid_guest_can_read:
    ldrb w1, [x0]
    mov w0, #0
    ret
    .size idroid_guest_can_read, .-idroid_guest_can_read
    .globl idroid_guest_can_write
    .type idroid_guest_can_write, %function
idroid_guest_can_write:
    .arch_extension lse
    ldaddb wzr, w1, [x0]
    mov w0, #0
    ret
    .size idroid_guest_can_write, .-idroid_guest_can_write
    .type idroid_guest_store32, %function
idroid_guest_store32:
    str w1, [x0]
    mov w0, #0
    ret
    .size idroid_guest_store32, .-idroid_guest_store32

// int idroid_guest_cas32(uint32_t* addr, uint32_t* expected, uint32_t desired)
// Fault-contained 32-bit sequentially-consistent compare-exchange on guest memory.
// Returns 1 on swap, 0 on mismatch (*expected updated), -1 on SIGSEGV/SIGBUS.
// signals.cpp handles vm::write_held and memobj::on_write_fault before redirecting
// any remaining fault in [fault_lo, fault_hi) to recover.
    .globl idroid_guest_cas32
    .type idroid_guest_cas32, %function
idroid_guest_cas32:
    ldr w3, [x1]
1:  ldaxr w4, [x0]
    cmp w4, w3
    b.ne 2f
    stlxr w5, w2, [x0]
idroid_guest_word_fault_hi:
    cbnz w5, 1b
    mov w0, #1
    ret
2:  clrex
    str w4, [x1]
    mov w0, #0
    ret
idroid_guest_word_recover:
    clrex
    mov w0, #-1
    ret
    .size idroid_guest_cas32, .-idroid_guest_cas32

// The kind of answer each BSD call below FAST_BSD_CALLS gets in idroid_fast_svc_entry.
    .section .rodata
.Lfast_bsd_kind:
    .zero 20                            // 0..19
    .byte FAST_GETPID                   // 20 getpid
    .zero 3
    .byte FAST_GETUID, FAST_GETEUID     // 24 getuid, 25 geteuid
    .zero 13
    .byte FAST_GETPPID                  // 39 getppid
    .zero 3
    .byte FAST_GETEGID                  // 43 getegid
    .zero 3
    .byte FAST_GETGID                   // 47 getgid
    .zero 130
    .byte FAST_ZERO, FAST_ZERO, FAST_ZERO  // 178 kdebug_trace_string, 179 kdebug_trace64, 180 kdebug_trace
    .zero 191                           // (327 issetugid: its image may be set-user-ID, the slow path)
    .byte FAST_THREAD_SELFID            // 372 thread_selfid
    .if . - .Lfast_bsd_kind != FAST_BSD_CALLS
    .error "FAST_BSD_CALLS does not match .Lfast_bsd_kind"
    .endif

    .section .note.GNU-stack,"",%progbits
