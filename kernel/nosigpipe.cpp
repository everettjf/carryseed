// SPDX-License-Identifier: GPL-3.0-or-later

#include "nosigpipe.h"

#include <errno.h>
#include <fcntl.h>
#include <time.h>

#include <atomic>

#include "shm.h"

namespace idroid::nosigpipe {
namespace {

// Linux has no such flag on a file. It keeps with each open file, of any kind, which signal is
// to say that the file is ready (F_SETSIG), for files with O_ASYNC, which no guest's file is
// given: that place holds the flag, as SIGPIPE's number.
constexpr int kMark = SIGPIPE;

// Whether any process ever set one: until then a write asks nothing.
std::atomic<uint32_t>* g_used = nullptr;

sigset_t only_sigpipe() {
  sigset_t set;
  sigemptyset(&set);
  sigaddset(&set, SIGPIPE);
  return set;
}

bool pending() {
  sigset_t set;
  return sigpending(&set) == 0 && sigismember(&set, SIGPIPE) == 1;
}

}  // namespace

void init() { g_used = shm::make<std::atomic<uint32_t>>(); }

int get(int fd) {
  int sig = fcntl(fd, F_GETSIG);
  return sig < 0 ? -1 : sig == kMark;
}

int set(int fd, bool on) {
  if (on && g_used) g_used->store(1, std::memory_order_release);
  return fcntl(fd, F_SETSIG, on ? kMark : 0);
}

Quiet::Quiet(int fd) {
  if (!g_used || !g_used->load(std::memory_order_acquire)) return;
  const int before = errno;
  if (get(fd) == 1) {
    const sigset_t set = only_sigpipe();
    on_ = pthread_sigmask(SIG_BLOCK, &set, &old_) == 0;
    was_pending_ = on_ && pending();
  }
  errno = before;
}

Quiet::~Quiet() {
  if (!on_) return;
  const int before = errno;
  if (!was_pending_ && pending()) {
    const sigset_t set = only_sigpipe();
    const timespec now{};
    while (sigtimedwait(&set, nullptr, &now) < 0 && errno == EINTR) {}
  }
  if (sigismember(&old_, SIGPIPE) == 0) {
    const sigset_t set = only_sigpipe();
    pthread_sigmask(SIG_UNBLOCK, &set, nullptr);
  }
  errno = before;
}

}  // namespace idroid::nosigpipe
