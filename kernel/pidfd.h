// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once
#include <sys/syscall.h>
#include <unistd.h>

#include <cerrno>

namespace idroid::pidfd {

inline int open(pid_t pid) {
  return static_cast<int>(syscall(SYS_pidfd_open, pid, 0u));
}

inline int duplicate(pid_t pid, int fd) {
  int pfd = open(pid);
  if (pfd < 0) return -1;
  int copy = static_cast<int>(syscall(SYS_pidfd_getfd, pfd, fd, 0u));
  int err = errno;
  close(pfd);
  errno = err;
  return copy;
}

}  // namespace idroid::pidfd
