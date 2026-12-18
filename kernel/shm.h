// SPDX-License-Identifier: GPL-3.0-or-later

// Kernel memory shared by every guest process: one memfd mapped by the first ikernel
// process before anything else and inherited by fork at the same address, so pointers
// into it are valid in every process. Holds the IPC tables, messages and the process
// table. Locks and futexes in it are process-shared.
#pragma once
#include <cstddef>
#include <cstdint>

#include <atomic>

namespace idroid::shm {

// Maps the arena (call once, in the first process).
void init();
// In a forked child, before it takes any lock: its thread is another than the parent's.
void forked();

// Allocation from the arena (zeroed). Thread- and process-safe.
void* alloc(size_t size);
// Uninitialized allocation from the arena (caller overwrites all bytes).
void* alloc_raw(size_t size);
void free(void* p);
// Zeroes [p, p+len) of arena memory, giving whole pages back to the system.
void zero(void* p, size_t len);
template <typename T>
T* make(size_t count = 1) { return static_cast<T*>(alloc(sizeof(T) * count)); }

// A futex lock that works across processes (shared, not private, futexes). The word
// holds the owner's thread id: if a process dies holding the lock (SIGKILL from launchd,
// a crash inside the kernel), a locker that has waited a while finds the owner gone and
// takes it. (Not Linux's robust futex list: Android's seccomp filter for app processes
// rejects set_robust_list.)
// Cached calling thread id (reset on fork in forked()).
extern thread_local uint32_t t_tid;

class Lock {
 public:
  inline void lock() {
    uint32_t tid = t_tid;
    uint32_t expected = 0;
    if (__builtin_expect(tid != 0 && s_.compare_exchange_strong(expected, tid, std::memory_order_acquire,
                                                                std::memory_order_relaxed),
                         1))
      return;
    lock_slow();
  }
  inline void unlock() {
    uint32_t v = s_.exchange(0, std::memory_order_release);
    if (__builtin_expect((v & 0x80000000u /*FUTEX_WAITERS*/) != 0, 0)) unlock_slow();
  }

  std::atomic<uint32_t> s_{0};

 private:
  void lock_slow();
  void unlock_slow();
};

struct Hold {
  explicit Hold(Lock& l) : l_(l) { l_.lock(); }
  ~Hold() { l_.unlock(); }
  Hold(const Hold&) = delete;
  Hold& operator=(const Hold&) = delete;
  Lock& l_;
};

// Shared futex helpers.
void wake_all(std::atomic<uint32_t>* word);
// Wakes waiters on *word without modifying *word (for unlock-before-wake after incrementing under lock).
void futex_wake_one(std::atomic<uint32_t>* word);
void futex_wake_n(std::atomic<uint32_t>* word, int count);
void futex_wake_all(std::atomic<uint32_t>* word);
// Waits while *word == expect; timeout_ns < 0: forever. Returns false on timeout.
// interrupted, when given, says a signal ended the wait (futex EINTR) rather than a
// wake: the caller decides whether to re-enter or report it, as XNU's abortable waits do.
bool wait(std::atomic<uint32_t>* word, uint32_t expect, int64_t timeout_ns,
          bool* interrupted = nullptr);
// Same futex wait without releasing the workqueue's constrained concurrency slot.
bool wait_raw(std::atomic<uint32_t>* word, uint32_t expect, int64_t timeout_ns,
              bool* interrupted = nullptr);

}  // namespace idroid::shm
