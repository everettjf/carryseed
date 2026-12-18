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
// Leaf fast-path register save slots inside fast_uc.uc_mcontext.regs (dead until slow path).
#define TH_LEAF_X0  (TH_FAST_MC + MC_REGS + 0*8)
#define TH_LEAF_X1  (TH_FAST_MC + MC_REGS + 1*8)
#define TH_LEAF_X2  (TH_FAST_MC + MC_REGS + 2*8)
#define TH_LEAF_X8  (TH_FAST_MC + MC_REGS + 8*8)

// Linux arm64 syscall numbers (asm-generic/unistd.h) for leaf fast paths.
// seccomp only traps guest PCs in [kGuestLo, kGuestHi), so svc #0 here runs natively.
#define LINUX_NR_FCNTL       25
#define LINUX_NR_LSEEK       62
#define LINUX_NR_FUTEX       98
#define LINUX_NR_SCHED_YIELD 124
#define LINUX_FUTEX_WAKE         1
#define LINUX_FUTEX_WAKE_PRIVATE 129
#define IDROID_PRIVATE_FD_LO     2000

// Check whether any pending suspend, autoreap, or guest signal requires the slow path.
// Clobbers only x15 and x16; preserves NZCV and all guest registers.
.macro FAST_BAIL_IF_PENDING
    ldr  w15, [x17, #TH_SUSPEND]
    cbnz w15, idroid_fast_svc_slow
    adrp x15, g_need_reap_children
    ldrb w15, [x15, :lo12:g_need_reap_children]
    cbnz w15, idroid_fast_svc_slow
    adrp x15, g_sigchld_autoreap
    ldrb w15, [x15, :lo12:g_sigchld_autoreap]
    cbnz w15, idroid_fast_svc_slow
    ldr  w15, [x17, #TH_PENDING_SIGS]
    adrp x16, g_pending_guest_sigs
    ldr  w16, [x16, :lo12:g_pending_guest_sigs]
    orr  w15, w15, w16
    cbnz w15, idroid_fast_svc_slow
.endm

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
    // Zero-context-save fast paths for high-frequency side-effect-free calls:
    //   Mach: mach_absolute_time (-3), mach_continuous_time (-4),
    //         task_self_trap (-28), host_self_trap (-29)
    //   BSD:  getpid (20), kdebug_trace_string/64/trace (178/179/180),
    //         issetugid (327), thread_selfid (372)
    // Preserves TPIDR_EL0, SP, Q0..Q31, and all GPRs except return reg(s) and x17.
    ldr  x16, [x17, #TH_TMP16]
    // Split BSD syscalls (>= 0) from Mach traps (< 0) without clobbering NZCV.
    tbz  x16, #63, .Lfast_check_bsd
    add  w15, w16, #3
    cbz  w15, .Lfast_time
    add  w15, w16, #4
    cbz  w15, .Lfast_time
    // Bail to slow path if trap/enter logging is active.
    adrp x15, g_fast_log_trap
    ldrb w15, [x15, :lo12:g_fast_log_trap]
    cbnz w15, idroid_fast_svc_slow
    // Check Mach fast traps: -28 task_self, -29 host_self, -59..-61 swtch/thread_switch.
    add  x15, x16, #28
    cbz  x15, .Lfast_task_self
    add  x15, x16, #29
    cbz  x15, .Lfast_host_self
    add  x15, x16, #61                  // -61..-59 -> 0..2
    tbnz x15, #63, idroid_fast_svc_slow
    sub  x15, x15, #3
    tbnz x15, #63, .Lfast_sched_yield
    b    idroid_fast_svc_slow
.Lfast_check_bsd:
    // Bail to slow path if trap/enter logging is active.
    adrp x15, g_fast_log_trap
    ldrb w15, [x15, :lo12:g_fast_log_trap]
    cbnz w15, idroid_fast_svc_slow
    // O(1) bounds check (0 <= x16 < 576) and dispatch table lookup without touching NZCV.
    sub  x15, x16, #576
    tbz  x15, #63, idroid_fast_svc_slow
    adrp x15, .Lfast_bsd_table
    add  x15, x15, :lo12:.Lfast_bsd_table
    ldrb w15, [x15, x16]
    cbz  w15, idroid_fast_svc_slow
    adr  x16, .Lfast_bsd_jt
    ldrsw x15, [x16, x15, lsl #2]
    add  x16, x16, x15
    br   x16

    .p2align 2
.Lfast_bsd_jt:
    .word idroid_fast_svc_slow - .Lfast_bsd_jt  // 0: slow
    .word .Lfast_getpid - .Lfast_bsd_jt         // 1: 20 getpid
    .word .Lfast_getuid - .Lfast_bsd_jt         // 2: 24 getuid
    .word .Lfast_geteuid - .Lfast_bsd_jt        // 3: 25 geteuid
    .word .Lfast_getppid - .Lfast_bsd_jt        // 4: 39 getppid
    .word .Lfast_getegid - .Lfast_bsd_jt        // 5: 43 getegid
    .word .Lfast_getgid - .Lfast_bsd_jt         // 6: 47 getgid
    .word .Lfast_fcntl - .Lfast_bsd_jt          // 7: 92/406 fcntl(F_GETFD)
    .word .Lfast_bsd_zero - .Lfast_bsd_jt       // 8: 178..180 kdebug_trace*, 327 issetugid
    .word .Lfast_lseek - .Lfast_bsd_jt          // 9: 199 lseek
    .word .Lfast_thread_selfid - .Lfast_bsd_jt  // 10: 372 thread_selfid
    .word .Lfast_ulock_wait - .Lfast_bsd_jt     // 11: 515/544 ulock_wait(2)
    .word .Lfast_ulock_wake - .Lfast_bsd_jt     // 12: 516 ulock_wake

.Lfast_sched_yield:
    FAST_BAIL_IF_PENDING
    str  x8, [x17, #TH_LEAF_X8]
    mov  w8, #LINUX_NR_SCHED_YIELD
    svc  #0
    ldr  x8, [x17, #TH_LEAF_X8]
    mov  x0, #0
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17

.Lfast_ulock_wake:
    FAST_BAIL_IF_PENDING
    and  w16, w0, #0xFF                 // ulock type
    sub  w15, w16, #3
    cbz  w15, .Lulw_shared
    sub  w15, w16, #4
    cbz  w15, .Lulw_shared
    sub  w15, w16, #6
    cbz  w15, .Lulw_shared
    mov  w15, #LINUX_FUTEX_WAKE_PRIVATE
    b    .Lulw_op_ok
.Lulw_shared:
    mov  w15, #LINUX_FUTEX_WAKE
.Lulw_op_ok:
    mov  w16, #1
    tbz  w0, #8, .Lulw_cnt_ok           // ULF_WAKE_ALL = 0x100
    mov  w16, #0x7fffffff
.Lulw_cnt_ok:
    str  x0, [x17, #TH_LEAF_X0]
    str  x1, [x17, #TH_LEAF_X1]
    str  x2, [x17, #TH_LEAF_X2]
    str  x8, [x17, #TH_LEAF_X8]
    mov  x0, x1                         // addr
    mov  w1, w15                        // futex_op
    mov  w2, w16                        // count
    mov  w8, #LINUX_NR_FUTEX
    svc  #0
    tbnz x0, #63, .Lulw_err             // negative Linux errno -> slow path
    cbz  x0, .Lulw_enoent
    ldr  x2, [x17, #TH_LEAF_X2]
    ldr  x8, [x17, #TH_LEAF_X8]
    mov  x0, #0
    mov  x1, #0
    cmn  xzr, xzr                       // Carry = 0 (BSD success)
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17
.Lulw_enoent:
    ldr  w15, [x17, #TH_LEAF_X0]        // original op
    ldr  x2, [x17, #TH_LEAF_X2]
    ldr  x8, [x17, #TH_LEAF_X8]
    tbz  w15, #24, .Lulw_enoent_errno   // ULF_NO_ERRNO = 0x01000000
    mov  x0, #-2                        // -ENOENT
    mov  x1, #0
    cmn  xzr, xzr                       // Carry = 0
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17
.Lulw_enoent_errno:
    mov  x0, #2                         // Darwin ENOENT
    mov  x1, #0
    cmp  xzr, xzr                       // Carry = 1 (BSD error)
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17
.Lulw_err:
    ldr  x0, [x17, #TH_LEAF_X0]
    ldr  x1, [x17, #TH_LEAF_X1]
    ldr  x2, [x17, #TH_LEAF_X2]
    ldr  x8, [x17, #TH_LEAF_X8]
    b    idroid_fast_svc_slow

.Lfast_ulock_wait:
    FAST_BAIL_IF_PENDING
    and  w15, w0, #0xFF                 // ulock type
    sub  w16, w15, #1                   // UL_COMPARE_AND_WAIT
    cbz  w16, .Lulwait_32
    sub  w16, w15, #3                   // UL_COMPARE_AND_WAIT_SHARED
    cbz  w16, .Lulwait_32
    sub  w16, w15, #2                   // UL_UNFAIR_LOCK
    cbnz w16, idroid_fast_svc_slow
    adrp x16, g_fast_ulock_waiters
    ldr  w16, [x16, :lo12:g_fast_ulock_waiters]
    cbnz w16, idroid_fast_svc_slow
.Lulwait_32:
    and  x16, x1, #3                    // require 4-byte alignment
    cbnz x16, idroid_fast_svc_slow
    movz x16, #1, lsl #32               // kGuestLo = 0x100000000
    sub  x16, x1, x16
    tbnz x16, #63, idroid_fast_svc_slow
    adrp x16, g_fast_guest_hi
    ldr  x16, [x16, :lo12:g_fast_guest_hi]
    sub  x16, x16, #3                   // require addr + 4 <= g_fast_guest_hi
    sub  x16, x1, x16
    tbz  x16, #63, idroid_fast_svc_slow
    .globl idroid_fast_ulock_load
idroid_fast_ulock_load:
    ldar w16, [x1]
    eor  w16, w16, w2
    cbz  w16, idroid_fast_svc_slow      // value matches -> must sleep in slow path
    sub  w15, w15, #2
    cbnz w15, .Lulwait_ok
    adrp x16, g_fast_ulock_waiters
    add  x16, x16, :lo12:g_fast_ulock_waiters
    ldar w16, [x16]
    cbnz w16, idroid_fast_svc_slow
.Lulwait_ok:
    mov  x0, #0
    mov  x1, #0
    cmn  xzr, xzr                       // Carry = 0 (BSD success)
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17

.Lfast_lseek:
    FAST_BAIL_IF_PENDING
    sxtw x15, w0
    tbnz x15, #63, idroid_fast_svc_slow // fd < 0
    sub  x15, x15, #IDROID_PRIVATE_FD_LO
    tbz  x15, #63, idroid_fast_svc_slow // fd >= kPrivate
    tbnz x2, #63, idroid_fast_svc_slow  // whence < 0
    sub  x15, x2, #3
    tbz  x15, #63, idroid_fast_svc_slow // whence >= 3 (SEEK_HOLE/SEEK_DATA)
    str  x0, [x17, #TH_LEAF_X0]
    str  x8, [x17, #TH_LEAF_X8]
    mov  w0, w0
    mov  w8, #LINUX_NR_LSEEK
    svc  #0
    tbnz x0, #63, .Llseek_err
    ldr  x8, [x17, #TH_LEAF_X8]
    mov  x1, #0
    cmn  xzr, xzr                       // Carry = 0
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17
.Llseek_err:
    ldr  x0, [x17, #TH_LEAF_X0]
    ldr  x8, [x17, #TH_LEAF_X8]
    b    idroid_fast_svc_slow

.Lfast_fcntl:
    sub  w15, w1, #1                    // F_GETFD == 1
    cbnz w15, idroid_fast_svc_slow
    FAST_BAIL_IF_PENDING
    adrp x15, g_fast_has_necp
    ldrb w15, [x15, :lo12:g_fast_has_necp]
    cbnz w15, idroid_fast_svc_slow
    sxtw x15, w0
    tbnz x15, #63, idroid_fast_svc_slow
    sub  x15, x15, #IDROID_PRIVATE_FD_LO
    tbz  x15, #63, idroid_fast_svc_slow
    str  x0, [x17, #TH_LEAF_X0]
    str  x8, [x17, #TH_LEAF_X8]
    mov  w0, w0
    mov  w8, #LINUX_NR_FCNTL
    svc  #0
    tbnz x0, #63, .Llseek_err
    ldr  x8, [x17, #TH_LEAF_X8]
    mov  x1, #0
    cmn  xzr, xzr                       // Carry = 0
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17

.Lfast_task_self:
    mov  w15, #0x103                    // ipc::kTaskName
    b    .Lfast_mach_ret
.Lfast_host_self:
    mov  w15, #0x203                    // ipc::kHostName
.Lfast_mach_ret:
    ldr  w16, [x17, #TH_SUSPEND]
    cbnz w16, idroid_fast_svc_slow
    adrp x16, g_need_reap_children
    ldrb w16, [x16, :lo12:g_need_reap_children]
    cbnz w16, idroid_fast_svc_slow
    adrp x16, g_sigchld_autoreap
    ldrb w16, [x16, :lo12:g_sigchld_autoreap]
    cbnz w16, idroid_fast_svc_slow
    ldr  w16, [x17, #TH_PENDING_SIGS]
    cbnz w16, idroid_fast_svc_slow
    adrp x16, g_pending_guest_sigs
    ldr  w16, [x16, :lo12:g_pending_guest_sigs]
    cbnz w16, idroid_fast_svc_slow
    mov  x0, x15
    ldr  x15, [x17, #TH_TMP15]
    ldr  x16, [x17, #TH_TMP16]
    ldr  x17, [x17, #TH_FAST_MC + MC_PC]
    br   x17

.Lfast_bsd_zero:
    mov  x15, #0
    b    .Lfast_bsd_ret
.Lfast_getpid:
    adrp x15, g_fast_self_pid
    ldr  w15, [x15, :lo12:g_fast_self_pid]
    cbz  w15, idroid_fast_svc_slow
    b    .Lfast_bsd_ret
.Lfast_getppid:
    adrp x15, g_fast_ppid_ptr
    ldr  x15, [x15, :lo12:g_fast_ppid_ptr]
    cbz  x15, idroid_fast_svc_slow
    ldr  w15, [x15]
    b    .Lfast_bsd_ret
.Lfast_getuid:
    adrp x16, g_fast_cred_assumed
    ldrb w16, [x16, :lo12:g_fast_cred_assumed]
    cbnz w16, idroid_fast_svc_slow
    adrp x15, g_fast_cred_ptr
    ldr  x15, [x15, :lo12:g_fast_cred_ptr]
    cbz  x15, idroid_fast_svc_slow
    ldr  w15, [x15, #0]                 // Cred::ruid
    b    .Lfast_bsd_ret
.Lfast_geteuid:
    adrp x16, g_fast_cred_assumed
    ldrb w16, [x16, :lo12:g_fast_cred_assumed]
    cbnz w16, idroid_fast_svc_slow
    adrp x15, g_fast_cred_ptr
    ldr  x15, [x15, :lo12:g_fast_cred_ptr]
    cbz  x15, idroid_fast_svc_slow
    ldr  w15, [x15, #4]                 // Cred::euid
    b    .Lfast_bsd_ret
.Lfast_getgid:
    adrp x16, g_fast_cred_assumed
    ldrb w16, [x16, :lo12:g_fast_cred_assumed]
    cbnz w16, idroid_fast_svc_slow
    adrp x15, g_fast_cred_ptr
    ldr  x15, [x15, :lo12:g_fast_cred_ptr]
    cbz  x15, idroid_fast_svc_slow
    ldr  w15, [x15, #12]                // Cred::rgid
    b    .Lfast_bsd_ret
.Lfast_getegid:
    adrp x16, g_fast_cred_assumed
    ldrb w16, [x16, :lo12:g_fast_cred_assumed]
    cbnz w16, idroid_fast_svc_slow
    adrp x15, g_fast_cred_ptr
    ldr  x15, [x15, :lo12:g_fast_cred_ptr]
    cbz  x15, idroid_fast_svc_slow
    ldr  w15, [x15, #16]                // Cred::egid
    b    .Lfast_bsd_ret
.Lfast_thread_selfid:
    ldr  w15, [x17, #TH_HOST_TID]
    cbz  w15, idroid_fast_svc_slow
.Lfast_bsd_ret:
    ldr  w16, [x17, #TH_SUSPEND]
    cbnz w16, idroid_fast_svc_slow
    adrp x16, g_need_reap_children
    ldrb w16, [x16, :lo12:g_need_reap_children]
    cbnz w16, idroid_fast_svc_slow
    adrp x16, g_sigchld_autoreap
    ldrb w16, [x16, :lo12:g_sigchld_autoreap]
    cbnz w16, idroid_fast_svc_slow
    ldr  w16, [x17, #TH_PENDING_SIGS]
    cbnz w16, idroid_fast_svc_slow
    adrp x16, g_pending_guest_sigs
    ldr  w16, [x16, :lo12:g_pending_guest_sigs]
    cbnz w16, idroid_fast_svc_slow
    mov  x0, x15
    mov  x1, #0
    cmn  xzr, xzr                       // adds xzr, xzr, xzr: clear Carry flag (BSD success) in 1 cycle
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
    cbnz w15, idroid_fast_svc_slow
    adrp x15, g_need_reap_children
    ldrb w15, [x15, :lo12:g_need_reap_children]
    cbnz w15, idroid_fast_svc_slow
    adrp x15, g_sigchld_autoreap
    ldrb w15, [x15, :lo12:g_sigchld_autoreap]
    cbnz w15, idroid_fast_svc_slow
    ldr  w15, [x17, #TH_PENDING_SIGS]
    adrp x16, g_pending_guest_sigs
    ldr  w16, [x16, :lo12:g_pending_guest_sigs]
    orr  w15, w15, w16
    cbz  w15, .Lfast_time_no_sig
    ldr  w16, [x17, #TH_SIGMASK]
    bic  w15, w15, w16
    cbnz w15, idroid_fast_svc_slow
.Lfast_time_no_sig:
    adrp x15, g_fast_time_mode
    ldr  w15, [x15, :lo12:g_fast_time_mode]
    cbz  w15, idroid_fast_svc_slow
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

    .globl idroid_fast_svc_slow
idroid_fast_svc_slow:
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
    .globl idroid_guest_load32
    .type idroid_guest_store32, %function
idroid_guest_word_fault_lo:
idroid_guest_store32:
    str w1, [x0]
    mov w0, #0
    ret
    .size idroid_guest_store32, .-idroid_guest_store32

// int idroid_guest_load32(const uint32_t* addr, uint32_t* out)
// Fault-contained 32-bit acquire load from guest memory. Returns 0 on success, -1 on fault.
    .type idroid_guest_load32, %function
idroid_guest_load32:
    ldar w2, [x0]
    str w2, [x1]
    mov w0, #0
    ret
    .size idroid_guest_load32, .-idroid_guest_load32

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

    .section .rodata
    .p2align 3
.Lfast_bsd_table:
    .zero 20                            // 0..19
    .byte 1                             // 20: getpid
    .zero 3                             // 21..23
    .byte 2, 3                          // 24: getuid, 25: geteuid
    .zero 13                            // 26..38
    .byte 4                             // 39: getppid
    .zero 3                             // 40..42
    .byte 5                             // 43: getegid
    .zero 3                             // 44..46
    .byte 6                             // 47: getgid
    .zero 44                            // 48..91
    .byte 7                             // 92: fcntl
    .zero 85                            // 93..177
    .byte 8, 8, 8                       // 178..180: kdebug_trace*
    .zero 18                            // 181..198
    .byte 9                             // 199: lseek
    .zero 127                           // 200..326
    .byte 8                             // 327: issetugid
    .zero 44                            // 328..371
    .byte 10                            // 372: thread_selfid
    .zero 33                            // 373..405
    .byte 7                             // 406: fcntl_nocancel
    .zero 108                           // 407..514
    .byte 11, 12                        // 515: ulock_wait, 516: ulock_wake
    .zero 27                            // 517..543
    .byte 11                            // 544: ulock_wait2
    .zero 31                            // 545..575
    .if (. - .Lfast_bsd_table) != 576
    .error ".Lfast_bsd_table size mismatch"
    .endif

    .section .note.GNU-stack,"",%progbits
