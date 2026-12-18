// SPDX-License-Identifier: GPL-3.0-or-later

// Complete the I/O in the submitting thread: a request may already be done when
// submission returns. This avoids a worker holding guest pointers across exec.
// Keep the status and byte count until the guest collects them with aio_return.
#include <fcntl.h>
#include <time.h>
#include <unistd.h>

#include "darwin.h"
#include "fileport.h"
#include "log.h"
#include "memobj.h"
#include "proc.h"
#include "shm.h"
#include "torch.h"
#include "trap.h"
#include "vm.h"
#include "gen/trap_names.inc"

namespace idroid::trap {
namespace {

using namespace idroid::gen;
namespace d = idroid::darwin;

// Darwin LP64 layout and values from the public SDK's <sys/aio.h>,
// <sys/signal.h> and <fcntl.h>. Guest pointers are 64-bit addresses.
struct Event {
  int32_t notify, signo;
  uint64_t value, function, attributes;
};
struct AioCB {
  int32_t fd;
  int64_t offset;
  uint64_t buf, bytes;
  int32_t priority;
  Event event;
  int32_t opcode;
};
static_assert(sizeof(AioCB) == 80 && offsetof(AioCB, event) == 40 && offsetof(AioCB, opcode) == 72);

constexpr int kNone = 0, kSignal = 1, kAllDone = 1;
constexpr int kNop = 0, kRead = 1, kWrite = 2, kNowait = 1, kWait = 2;
constexpr int kSync = 0x80, kCancelAll = static_cast<int>(0x80414c4c);

// Limits observed on macOS for outstanding requests and lio_listio respectively.
constexpr int kRequests = 256, kList = 32;
struct Request {
  uint64_t addr;
  bool done;
  Sys result;
};
Request g_requests[kRequests];
shm::Lock g_lock;
std::atomic<uint64_t> g_generation{0};
std::atomic<uint32_t> g_completion{0};
bool g_waiting;

bool valid(const Event& e) {
  return e.notify == kNone || (e.notify == kSignal && e.signo > 0 && e.signo < 32);
}

void notify(Ctx& c, const Event& e) {
  if (e.notify != kSignal) return;
  const uint64_t args[] = {static_cast<uint64_t>(proc::self_pid()), static_cast<uint64_t>(e.signo), 0};
  proc::kill(c, args);
}

Request* find(uint64_t addr) {
  for (auto& r : g_requests)
    if (r.addr == addr) return &r;
  return nullptr;
}

Sys status(uint64_t addr, bool reap) {
  shm::Hold h(g_lock);
  Request* r = addr ? find(addr) : nullptr;
  if (!r) return Sys::fail(d::EINVAL_);
  if (!r->done) return reap ? Sys::fail(d::EINVAL_) : Sys::ok(d::EINPROGRESS_);
  if (!reap) return Sys::ok(r->result.err);
  // Darwin reports the transfer error through aio_error, the byte count here.
  uint64_t bytes = r->result.v0;
  *r = {};
  return Sys::ok(bytes);
}

int64_t now_ns() {
  timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000000000LL + t.tv_nsec;
}

Sys suspend(uint64_t list, int count, uint64_t timeout) {
  if (count <= 0 || count > kRequests) return Sys::fail(d::EINVAL_);
  int64_t deadline = 0;
  if (timeout) {
    int64_t ts[2];
    if (!copy_in(ts, timeout, sizeof ts)) return Sys::fail(d::EFAULT_);
    if (ts[0] < 0 || ts[1] < 0 || ts[1] >= 1000000000) return Sys::fail(d::EINVAL_);
    int64_t base = now_ns() + ts[1];
    deadline = ts[0] > (INT64_MAX - base) / 1000000000 ? INT64_MAX : base + ts[0] * 1000000000;
  }
  uint64_t addresses[kRequests];
  if (!copy_in(addresses, list, count * sizeof(uint64_t))) return Sys::fail(d::EFAULT_);
  // Only a concurrent submitter can still be inside its host I/O.
  for (;;) {
    uint32_t seq;
    {
      shm::Hold h(g_lock);
      bool pending = false;
      for (int i = 0; i < count; ++i) {
        if (!addresses[i]) continue;
        if (Request* r = find(addresses[i])) {
          if (r->done) return Sys::ok();
          pending = true;
        }
      }
      if (!pending) return Sys::fail(d::EINVAL_);
      seq = g_completion.load();
      g_waiting = true;
    }
    int64_t left = timeout ? deadline - now_ns() : -1;
    if (timeout && left <= 0) return Sys::fail(d::EAGAIN_);
    bool interrupted;
    if (!shm::wait(&g_completion, seq, left, &interrupted)) return Sys::fail(d::EAGAIN_);
    if (interrupted) return Sys::fail(d::EINTR_);
  }
}

void wake_waiters() {
  if (g_waiting) {
    g_waiting = false;
    shm::wake_all(&g_completion);
  }
}

// A list entry uses its own opcode. Standalone operations ignore that field.
Sys submit(Ctx& c, int call, uint64_t addr, int sync, uint64_t generation, bool* failed) {
  AioCB cb;
  if (!copy_in(&cb, addr, sizeof cb)) return Sys::fail(d::EFAULT_);
  bool flush = call == B_aio_fsync;
  int op = call == B_lio_listio ? cb.opcode : call == B_aio_read ? kRead : kWrite;
  if (op != kRead && op != kWrite && op != kNop) return Sys::fail(d::EINVAL_);
  if (!valid(cb.event)) return Sys::fail(d::EINVAL_);
  if (op != kNop) {
    if (cb.fd < 0 || cb.fd == kLogFd || fileport::is_endpoint(cb.fd) || proc::is_image_fd(cb.fd) ||
        memobj::is_internal_fd(cb.fd))
      return Sys::fail(d::EBADF_);
    int flags = fcntl(cb.fd, F_GETFL);
    if (flags < 0 || (flags & O_ACCMODE) == (op == kRead ? O_WRONLY : O_RDONLY))
      return Sys::fail(d::EBADF_);
    if (op == kWrite && torch::is_inherited_writable(cb.fd)) return Sys::fail(d::EPERM_);
    if (!flush) {
      if (!cb.buf || cb.offset < 0 || cb.bytes > INT32_MAX) return Sys::fail(d::EINVAL_);
      if (cb.bytes && !vm::range_in_guest(cb.buf, cb.bytes)) return Sys::fail(d::EFAULT_);
    }
  }

  // Reserve before touching the file. Never hold the table lock across a
  // blocking transfer or signal delivery (the handler may reap this request).
  Request* slot;
  {
    shm::Hold h(g_lock);
    if (find(addr)) return Sys::fail(d::EAGAIN_);
    slot = find(0);
    if (!slot) return Sys::fail(d::EAGAIN_);
    if (generation != g_generation) return Sys::fail(d::ECANCELED_);
    *slot = {addr, false, {}};
  }
  Sys result = Sys::ok();
  if (flush) {
    if ((sync == d::O_DSYNC_ ? fdatasync(cb.fd) : fsync(cb.fd)) < 0)
      result = Sys::fail(d::err(errno));
  } else if (op != kNop) {
    result = positioned_io(cb.fd, op == kWrite, cb.buf, cb.bytes, cb.offset, true);
  }
  {
    shm::Hold h(g_lock);
    if (generation != g_generation) return Sys::fail(d::ECANCELED_);
    slot->result = result;
    slot->done = true;
    wake_waiters();
  }
  if (failed && result.err) *failed = true;
  notify(c, cb.event);
  return Sys::ok();
}

Sys listio(Ctx& c, int mode, uint64_t list, int count, uint64_t event) {
  if ((mode != kWait && mode != kNowait) || count <= 0 || count > kList)
    return Sys::fail(d::EINVAL_);
  uint64_t generation = g_generation.load();
  uint64_t addresses[kList];
  if (!copy_in(addresses, list, count * sizeof(uint64_t))) return Sys::fail(d::EFAULT_);
  Event e{};
  if (mode == kNowait && event) {
    if (!copy_in(&e, event, sizeof e)) return Sys::fail(d::EFAULT_);
    if (!valid(e)) return Sys::fail(d::EINVAL_);
  }
  bool failed = false;
  for (int i = 0; i < count; ++i) {
    if (!addresses[i]) continue;
    Sys r = submit(c, B_lio_listio, addresses[i], 0, generation, &failed);
    if (r.err) return r;
  }
  notify(c, e);
  return mode == kWait && failed ? Sys::fail(d::EIO_) : Sys::ok();
}

}  // namespace

void reset_aio(bool fork_child) {
  // Only the child may drop a lock inherited from a vanished thread. On
  // exec, invalidate reservations even if an old host transfer finishes later.
  if (fork_child) g_lock.s_.store(0);
  shm::Hold h(g_lock);
  ++g_generation;
  for (auto& r : g_requests) r = {};
  wake_waiters();
}

Sys aio_call(Ctx& c, int n, const uint64_t* a) {
  switch (n) {
    case B_aio_read: case B_aio_write:
      return submit(c, n, a[0], 0, g_generation.load(), nullptr);
    case B_aio_fsync: {
      int op = static_cast<int>(a[0]);
      if (op && op != kSync && op != d::O_DSYNC_) return Sys::fail(d::EINVAL_);
      return submit(c, n, a[1], op, g_generation.load(), nullptr);
    }
    case B_aio_error: case B_aio_return:
      return status(a[0], n == B_aio_return);
    case B_aio_suspend: case B_aio_suspend_nocancel:
      return suspend(a[0], static_cast<int>(a[1]), a[2]);
    case B_aio_cancel: {
      int fd = static_cast<int>(a[0]);
      if (fd != kCancelAll &&
          (fd < 0 || fd == kLogFd || fileport::is_endpoint(fd) || proc::is_image_fd(fd) ||
           memobj::is_internal_fd(fd) || fcntl(fd, F_GETFD) < 0))
        return Sys::fail(d::EBADF_);
      return Sys::ok(kAllDone);
    }
    case B_lio_listio:
      return listio(c, static_cast<int>(a[0]), a[1], static_cast<int>(a[2]), a[3]);
    default: return Sys::fail(d::ENOSYS_);
  }
}

}  // namespace idroid::trap
