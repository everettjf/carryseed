// SPDX-License-Identifier: GPL-3.0-or-later

// Guest threads: pthreads (bsdthread_create/terminate) and the workqueue
// (workq_kernreturn), each a host thread running guest code natively.
#pragma once
#include <fcntl.h>
#include <cstdint>
#include <ucontext.h>

#include "trap.h"

namespace idroid::threads {

struct GuestRegs {
  uint64_t x[8];
  uint64_t sp, pc, x18;
};

// Values from bsdthread_register.
struct Registration {
  uint64_t thread_start, wqthread, pthread_size;
  uint32_t tsd_offset;
  uint32_t mach_thread_self_offset;  // the kernel stores the thread port in this TSD slot
};
extern Registration g_reg;

// Starts a host thread that enters guest code with these registers.
// `suspended`: the thread waits for thread_resume before it runs guest code
// (PTHREAD_START_SUSPENDED), and is there for thread_resume to find when this returns.
void spawn(const GuestRegs& r, uint32_t thread_port, bool suspended = false);

trap::Sys bsdthread_create(trap::Ctx& c, const uint64_t* a);
trap::Sys bsdthread_terminate(trap::Ctx& c, const uint64_t* a);
trap::Sys workq_kernreturn(trap::Ctx& c, const uint64_t* a);

// In a new process (fork) or after exec: forget the workqueue and workers of
// the old image (their host threads are gone).
void reset_after_fork();
// exec: other guest threads of the process end.
void kill_others();

// iOS's quality of service as the host's niceness (--no-qos-nice: off): a workqueue thread
// serving background or maintenance work runs at nice +6, utility at +2, user-interactive at
// -4 (when permitted), the rest at the process's own; PRIO_DARWIN_BG on a thread goes to +6.
extern bool g_qos_nice;
void qos_nice_init();
void qos_nice_apply(uint32_t qos);
void qos_nice_background(bool background);

// The workqueue kqueue has deliverable events: make sure a worker will collect them.
void kevent_request(bool manager);
// A workloop has events or a thread request: make sure a thread will serve it.
void workloop_request(uint64_t id, int32_t qos);

// Active constrained-worker tracking (installed by threads.cpp): entering a blocking host
// wait on a constrained worker releases its runnable concurrency slot and wakes a queued
// constrained request so capping runnable workers near ncpu cannot deadlock.
inline thread_local bool t_constrained_worker = false;
inline void (*g_blocking_enter)(bool*) = nullptr;
inline void (*g_blocking_leave)(bool) = nullptr;

inline bool fd_may_block(int fd) {
  if (__builtin_expect(!t_constrained_worker || g_blocking_enter == nullptr, 1)) return false;
  const int fl = fcntl(fd, F_GETFL);
  return fl >= 0 && !(fl & O_NONBLOCK);
}

struct BlockingGuard {
  bool active = false;
  explicit BlockingGuard(bool may_block = true) {
    if (__builtin_expect(may_block && t_constrained_worker && g_blocking_enter != nullptr, 0))
      g_blocking_enter(&active);
  }
  ~BlockingGuard() {
    if (__builtin_expect(active && g_blocking_leave != nullptr, 0))
      g_blocking_leave(active);
  }
  BlockingGuard(const BlockingGuard&) = delete;
  BlockingGuard& operator=(const BlockingGuard&) = delete;
};

}  // namespace idroid::threads
