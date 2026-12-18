// SPDX-License-Identifier: GPL-3.0-or-later

#include "shm.h"

#include <fcntl.h>
#include <linux/futex.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstddef>
#include <climits>
#include <cstring>
#include <new>
#include <ctime>

#include "log.h"
#include "threads.h"

namespace idroid::shm {
namespace {

// Arena: a header, then memory handed out in size classes (powers of two from 32 bytes to
// 1 MiB, each with a free list) and, above that, whole runs of pages from a bump pointer
// (large blocks are kept on their own free list by exact page count).
constexpr uint64_t kArenaSize = 8ull << 30;  // virtual; pages are allocated on touch
constexpr int kClasses = 16;                 // 32 << 0 .. 32 << 15 (1 MiB)
constexpr uint64_t kPunchedBit = 1ull << 63;

struct Block {  // header in front of every allocation
  uint64_t size;  // class size or page-run size (bit 63: pages past 4 KiB were punched via MADV_REMOVE)
  Block* next;    // free list link
};

// Pad each size class to 128 bytes (Apple Silicon L2/SLC cache-line size) to eliminate false sharing.
struct alignas(128) SizeClass {
  Lock lock;
  Block* head;
};

struct Header {
  alignas(128) Lock lock;
  uint64_t bump;  // offset of the first unused byte
  Block* free_large;
  uint64_t unpunched_large_bytes;
  SizeClass classes[kClasses];
};

Header* g_hdr;
uint8_t* g_base;

inline int class_of(size_t n) {
  if (n <= 32) return 0;
  const int b = 64 - __builtin_clzl(n - 1) - 5;
  return b < kClasses ? b : -1;
}

}  // namespace

// The calling thread's id, asked for once: gettid() is a system call each time, and every lock
// taken names its owner.
thread_local uint32_t t_tid = 0;

namespace {

constexpr uint32_t kWaiters = FUTEX_WAITERS, kTid = FUTEX_TID_MASK;
// How long a locker sleeps before it looks whether the owner still exists.
constexpr long kOwnerCheckNs = 100 * 1000 * 1000;
constexpr uint64_t kLookUs = 4;  // brief spin for short critical sections without starving preempted holders

inline uint64_t ticks() {
  uint64_t t;
  asm volatile("mrs %0, cntvct_el0" : "=r"(t));
  return t;
}
inline uint64_t tick_rate() {
  uint64_t f;
  asm volatile("mrs %0, cntfrq_el0" : "=r"(f));
  return f;
}

// Does thread `tid` (of any process) still run? /proc/<tid>/stat: "pid (comm) state ...";
// a zombie (a main thread that ended, a process nobody has reaped yet) holds nothing.
bool thread_alive(uint32_t tid) {
  char path[40], buf[256];
  snprintf(path, sizeof path, "/proc/%u/stat", tid);
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return errno != ENOENT && errno != ESRCH;  // cannot tell: assume it runs
  ssize_t n = read(fd, buf, sizeof buf - 1);
  close(fd);
  if (n <= 0) return false;
  buf[n] = 0;
  const char* paren = strrchr(buf, ')');
  return !(paren && paren[1] == ' ' && (paren[2] == 'Z' || paren[2] == 'X'));
}

}  // namespace

void forked() { t_tid = 0; }

void Lock::lock_slow() {
  const int saved_errno = errno;
  if (__builtin_expect(t_tid == 0, 0)) t_tid = static_cast<uint32_t>(gettid());
  const uint32_t tid = t_tid;
  bool waited = false, looked = false;
  while (true) {
    uint32_t v = s_.load(std::memory_order_relaxed);
    if ((v & kTid) == 0) {
      // Free: take it. After a wait keep the waiters bit, others may still sleep on it.
      uint32_t nv = tid | (waited || (v & kWaiters) ? kWaiters : 0);
      if (s_.compare_exchange_weak(v, nv, std::memory_order_acquire)) {
        errno = saved_errno;
        return;
      }
      continue;
    }
    if (!looked) {
      // Short spin for uncontended-microsecond critical sections; sleep quickly if the
      // holder is preempted or doing heavier work.
      looked = true;
      static const uint64_t kLimit = [] {
        uint64_t l = tick_rate() * kLookUs / 1000000;
        return l ? l : 1;
      }();
      uint64_t t0 = ticks();
      int iters = 0;
      do {
        asm volatile("yield");
        v = s_.load(std::memory_order_relaxed);
      } while ((v & kTid) != 0 && ((++iters & 15) != 0 || ticks() - t0 < kLimit));
      continue;
    }
    if (!(v & kWaiters)) {
      if (!s_.compare_exchange_weak(v, v | kWaiters, std::memory_order_relaxed)) continue;
      v |= kWaiters;
    }
    struct timespec ts = {0, kOwnerCheckNs};
    long r = syscall(SYS_futex, &s_, FUTEX_WAIT, v, &ts, nullptr, 0);
    waited = true;
    if (r < 0 && errno == ETIMEDOUT && !thread_alive(v & kTid)) {
      // The owner died holding it (SIGKILL from launchd, a crash inside the kernel):
      // whoever replaces the dead owner's word has the lock.
      if (s_.compare_exchange_strong(v, tid | kWaiters, std::memory_order_acquire)) {
        logf("ikernel: recovered a lock whose owner (thread %u) died", v & kTid);
        errno = saved_errno;
        return;
      }
    }
  }
}

void Lock::unlock_slow() {
  syscall(SYS_futex, &s_, FUTEX_WAKE, 1, nullptr, nullptr, 0);
}

void futex_wake_one(std::atomic<uint32_t>* w) {
  syscall(SYS_futex, w, FUTEX_WAKE, 1, nullptr, nullptr, 0);
}

void futex_wake_n(std::atomic<uint32_t>* w, int count) {
  if (count <= 0) return;
  syscall(SYS_futex, w, FUTEX_WAKE, count, nullptr, nullptr, 0);
}

void futex_wake_all(std::atomic<uint32_t>* w) {
  syscall(SYS_futex, w, FUTEX_WAKE, INT_MAX, nullptr, nullptr, 0);
}

void wake_all(std::atomic<uint32_t>* w) {
  w->fetch_add(1, std::memory_order_release);
  futex_wake_all(w);
}

bool wait_raw(std::atomic<uint32_t>* w, uint32_t expect, int64_t timeout_ns, bool* interrupted) {
  struct timespec ts, *tp = nullptr;
  if (timeout_ns >= 0) {
    ts = {static_cast<time_t>(timeout_ns / 1000000000), static_cast<long>(timeout_ns % 1000000000)};
    tp = &ts;
  }
  long r = syscall(SYS_futex, w, FUTEX_WAIT, expect, tp, nullptr, 0);
  if (interrupted) *interrupted = r < 0 && errno == EINTR;
  return !(r < 0 && errno == ETIMEDOUT);
}

bool wait(std::atomic<uint32_t>* w, uint32_t expect, int64_t timeout_ns, bool* interrupted) {
  threads::BlockingGuard bg;
  return wait_raw(w, expect, timeout_ns, interrupted);
}

void init() {
  int fd = static_cast<int>(syscall(SYS_memfd_create, "ikernel-shared", 1 /*MFD_CLOEXEC*/));
  if (fd < 0 || ftruncate(fd, static_cast<off_t>(kArenaSize)) != 0) fatal("shared arena: memfd");
  void* p = mmap(nullptr, kArenaSize, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_NORESERVE, fd, 0);
  if (p == MAP_FAILED) fatal("shared arena: mmap");
  close(fd);
  g_base = static_cast<uint8_t*>(p);
  g_hdr = reinterpret_cast<Header*>(g_base);
  new (g_hdr) Header();
  g_hdr->bump = (sizeof(Header) + 127) & ~127ull;
}

namespace {

void* alloc_impl(size_t n, bool zero_bytes) {
  int c = class_of(n + sizeof(Block));
  Block* b = nullptr;
  bool fresh = false;    // fresh arena memory is already zero (memfd pages)
  bool punched = false;  // large block whose pages past 4 KiB were punched via MADV_REMOVE
  if (c >= 0) {
    uint64_t size = 32ull << c;
    {
      Hold h(g_hdr->classes[c].lock);
      if ((b = g_hdr->classes[c].head)) {
        g_hdr->classes[c].head = b->next;
      }
    }
    if (!b) {
      const int batch = (size <= 1024) ? 4 : 1;
      Hold h(g_hdr->lock);
      uint64_t total = size * static_cast<uint64_t>(batch);
      if (g_hdr->bump + total > kArenaSize) total = size;
      if (g_hdr->bump + total <= kArenaSize) {
        uint64_t off = g_hdr->bump;
        g_hdr->bump += total;
        b = reinterpret_cast<Block*>(g_base + off);
        b->size = size;
        fresh = true;
        Block* extra_head = nullptr;
        Block* extra_tail = nullptr;
        for (uint64_t cur = off + size; cur < off + total; cur += size) {
          Block* e = reinterpret_cast<Block*>(g_base + cur);
          e->size = size;
          e->next = extra_head;
          if (!extra_tail) extra_tail = e;
          extra_head = e;
        }
        if (extra_head) {
          Hold ch(g_hdr->classes[c].lock);
          extra_tail->next = g_hdr->classes[c].head;
          g_hdr->classes[c].head = extra_head;
        }
      } else {
        Hold ch(g_hdr->classes[c].lock);
        if ((b = g_hdr->classes[c].head)) {
          g_hdr->classes[c].head = b->next;
        }
      }
      if (!b) fatal("shared arena exhausted");
    }
    b->size = size;
  } else {
    Hold h(g_hdr->lock);
    uint64_t size = (n + sizeof(Block) + 4095) & ~4095ull;
    Block** prev = &g_hdr->free_large;
    for (b = g_hdr->free_large; b; prev = &b->next, b = b->next)
      if ((b->size & ~kPunchedBit) == size) {
        punched = (b->size & kPunchedBit) != 0;
        if (!punched && g_hdr->unpunched_large_bytes >= size) g_hdr->unpunched_large_bytes -= size;
        *prev = b->next;
        break;
      }
    if (!b) {
      fresh = true;
      g_hdr->bump = (g_hdr->bump + 4095) & ~4095ull;
      if (g_hdr->bump + size > kArenaSize) fatal("shared arena exhausted");
      b = reinterpret_cast<Block*>(g_base + g_hdr->bump);
      g_hdr->bump += size;
    }
    b->size = size;
  }
  b->next = nullptr;
  void* r = b + 1;
  if (zero_bytes && !fresh) {
    // Punched large blocks already have zero pages past the first 4 KiB page; zero only the
    // first page's tail to avoid re-faulting every punched page back into RAM.
    const size_t zlen = punched ? std::min(n, static_cast<size_t>(4096 - sizeof(Block))) : n;
    if (zlen) memset(r, 0, zlen);
  }
  return r;
}

}  // namespace

void* alloc(size_t n) { return alloc_impl(n, true); }
void* alloc_raw(size_t n) { return alloc_impl(n, false); }

void zero(void* p, size_t len) {
  // Only punch holes via MADV_REMOVE for large buffers (>= 256 KiB): MADV_REMOVE on the shared
  // arena triggers unmap_mapping_range() and broadcast TLB shootdown IPI1s across all processes.
  if (len < (256u << 10)) {
    memset(p, 0, len);
    return;
  }
  uintptr_t a = reinterpret_cast<uintptr_t>(p), e = a + len;
  uintptr_t pa = (a + 4095) & ~uintptr_t{4095}, pe = e & ~uintptr_t{4095};
  if (pe <= pa) { memset(p, 0, len); return; }
  memset(p, 0, pa - a);
  if (madvise(reinterpret_cast<void*>(pa), pe - pa, MADV_REMOVE) != 0)
    memset(reinterpret_cast<void*>(pa), 0, pe - pa);
  memset(reinterpret_cast<void*>(pe), 0, e - pe);
}

void free(void* p) {
  if (!p) return;
  Block* b = static_cast<Block*>(p) - 1;
  const uint64_t bsize = b->size & ~kPunchedBit;
  int c = class_of(bsize);
  const bool small = c >= 0 && (32ull << c) == bsize;
  if (small) {
    Hold h(g_hdr->classes[c].lock);
    b->next = g_hdr->classes[c].head;
    g_hdr->classes[c].head = b;
    return;
  }
  // Retain up to 16 MiB of freed large blocks unpunched so repeated large Mach OOL/shared
  // allocations reuse hot pages without triggering broadcast MADV_REMOVE TLB shootdown IPI1s.
  constexpr uint64_t kMaxUnpunchedLarge = 16ull << 20;
  bool keep_hot = false;
  if (bsize <= (4ull << 20)) {
    Hold h(g_hdr->lock);
    if (g_hdr->unpunched_large_bytes + bsize <= kMaxUnpunchedLarge) {
      b->size = bsize;
      b->next = g_hdr->free_large;
      g_hdr->free_large = b;
      g_hdr->unpunched_large_bytes += bsize;
      keep_hot = true;
    }
  }
  if (keep_hot) return;
  // Give the large block's pages back to the memfd before taking the lock.
  const size_t tail = bsize > 4096 ? bsize - 4096 : 0;
  const bool punched = tail == 0 || madvise(reinterpret_cast<uint8_t*>(b) + 4096, tail, MADV_REMOVE) == 0;
  b->size = bsize | (punched ? kPunchedBit : 0);
  Hold h(g_hdr->lock);
  b->next = g_hdr->free_large;
  g_hdr->free_large = b;
}

}  // namespace idroid::shm
