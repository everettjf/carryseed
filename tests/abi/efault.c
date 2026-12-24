// SPDX-License-Identifier: GPL-3.0-or-later

// What a system call answers for a pointer to no memory of the caller's, or to memory it may
// not read or write: EFAULT, and never the end of the caller. The calls are made bare, as a
// wrapper of libc's may read its arguments itself. Each is made in a child of its own, so
// that one that ends its caller is a record too.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/uio.h>

#include "abi.h"

static char *none, *ro, *good;  // no access; read only (zeroes); a page of zeroes
static int file, dirfd, sock, udp, kq, pipes[2];

enum { IN = 1, OUT = 2 };

static int call(int n, long a, long b, long c, long d, long e, long f) {
  errno = 0;
  return (int)syscall(n, a, b, c, d, e, f) == -1 ? errno : 0;
}

// The call with its pointer P at an address nothing is mapped at, at memory without access,
// at the last bytes before it, and, where the kernel writes, at memory that is read only.
static void bad(const char* name, int way, int n, int at, long a, long b, long c, long d, long e, long f) {
  struct { const char* what; char* p; } with[] = {
      {"unmapped", (char*)16}, {"no access", none}, {"the end", none - 1}, {"read only", ro}};
  for (int i = 0; i < 4; ++i) {
    if (i == 2 && way == IN) continue;
    if (i == 3 && way == IN) continue;
    char key[96];
    snprintf(key, sizeof key, "%s, %s", name, with[i].what);
    int back[2];
    pipe(back);
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) {
      long arg[6] = {a, b, c, d, e, f};
      arg[at] = (long)with[i].p;
      alarm(5);
      int err = call(n, arg[0], arg[1], arg[2], arg[3], arg[4], arg[5]);
      write(back[1], &err, sizeof err);
      _exit(0);
    }
    close(back[1]);
    int err = -1, st = 0;
    read(back[0], &err, sizeof err);
    close(back[0]);
    waitpid(pid, &st, 0);
    if (WIFSIGNALED(st)) REC(key, "signal %d", WTERMSIG(st));
    else REC(key, "errno %d", err);
  }
}

#define G ((long)good)
#define ROOT ((long)"/")

int main(void) {
  char* m = mmap(0, 4 * 16384, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
  good = m;
  none = m + 16384;
  ro = m + 2 * 16384;
  mprotect(none, 16384, PROT_NONE);
  mprotect(ro, 16384, PROT_READ);
  const char* tmp = getenv("TMPDIR");
  char path[1024];
  snprintf(path, sizeof path, "%s/abi-efault.XXXXXX", tmp && *tmp ? tmp : "/tmp");
  file = mkstemp(path);
  unlink(path);
  char big[4096] = {1};
  write(file, big, sizeof big);
  lseek(file, 0, SEEK_SET);
  dirfd = open("/", O_RDONLY);
  sock = socket(AF_UNIX, SOCK_STREAM, 0);
  udp = socket(AF_INET, SOCK_DGRAM, 0);
  kq = kqueue();
  pipe(pipes);
  write(pipes[1], "abcd", 4);

  bad("read", OUT, SYS_read, 1, file, 0, 64, 0, 0, 0);
  bad("write", IN, SYS_write, 1, file, 0, 64, 0, 0, 0);
  bad("pread", OUT, SYS_pread, 1, file, 0, 64, 0, 0, 0);
  bad("pwrite", IN, SYS_pwrite, 1, file, 0, 64, 0, 0, 0);
  bad("readv", IN, SYS_readv, 1, file, 0, 1, 0, 0, 0);
  bad("writev", IN, SYS_writev, 1, file, 0, 1, 0, 0, 0);
  bad("open", IN, SYS_open, 0, 0, O_RDONLY, 0, 0, 0, 0);
  bad("openat", IN, SYS_openat, 1, dirfd, 0, O_RDONLY, 0, 0, 0);
  bad("access", IN, SYS_access, 0, 0, 0, 0, 0, 0, 0);
  bad("chdir", IN, SYS_chdir, 0, 0, 0, 0, 0, 0, 0);
  bad("mkdir", IN, SYS_mkdir, 0, 0, 0755, 0, 0, 0, 0);
  bad("rmdir", IN, SYS_rmdir, 0, 0, 0, 0, 0, 0, 0);
  bad("unlink", IN, SYS_unlink, 0, 0, 0, 0, 0, 0, 0);
  bad("rename from", IN, SYS_rename, 0, 0, (long)"/tmp/x", 0, 0, 0, 0);
  bad("chmod", IN, SYS_chmod, 0, 0, 0644, 0, 0, 0, 0);
  bad("truncate", IN, SYS_truncate, 0, 0, 0, 0, 0, 0, 0);
  bad("symlink to", IN, SYS_symlink, 0, 0, (long)"/tmp/x/y/z", 0, 0, 0, 0);
  bad("stat path", IN, SYS_stat64, 0, 0, G, 0, 0, 0, 0);
  bad("stat", OUT, SYS_stat64, 1, ROOT, 0, 0, 0, 0, 0);
  bad("lstat", OUT, SYS_lstat64, 1, ROOT, 0, 0, 0, 0, 0);
  bad("fstat", OUT, SYS_fstat64, 1, file, 0, 0, 0, 0, 0);
  bad("fstatat", OUT, SYS_fstatat64, 2, dirfd, (long)".", 0, 0, 0, 0);
  bad("statfs", OUT, SYS_statfs64, 1, ROOT, 0, 0, 0, 0, 0);
  bad("fstatfs", OUT, SYS_fstatfs64, 1, dirfd, 0, 0, 0, 0, 0);
  bad("getfsstat", OUT, SYS_getfsstat64, 0, 0, sizeof(struct statfs), MNT_NOWAIT, 0, 0, 0);
  bad("readlink path", IN, SYS_readlink, 0, 0, G, 64, 0, 0, 0);
  bad("getattrlist list", IN, SYS_getattrlist, 1, ROOT, 0, G, 512, 0, 0);
  bad("getxattr name", IN, SYS_getxattr, 1, ROOT, 0, 0, 0, 0, 0);
  bad("fcntl getlk", OUT, SYS_fcntl, 2, file, F_GETLK, 0, 0, 0, 0);
  bad("fcntl getpath", OUT, SYS_fcntl, 2, file, F_GETPATH, 0, 0, 0, 0);
  bad("ioctl fionread", OUT, SYS_ioctl, 2, pipes[0], FIONREAD, 0, 0, 0, 0);
  bad("ioctl fionbio", IN, SYS_ioctl, 2, sock, FIONBIO, 0, 0, 0, 0);
  bad("pipe poll", IN, SYS_poll, 0, 0, 1, 0, 0, 0, 0);
  bad("select read", OUT, SYS_select, 1, 8, 0, 0, 0, G, 0);
  bad("select timeout", IN, SYS_select, 4, 0, 0, 0, 0, 0, 0);
  bad("gettimeofday", OUT, SYS_gettimeofday, 0, 0, 0, 0, 0, 0, 0);
  bad("getitimer", OUT, SYS_getitimer, 1, ITIMER_REAL, 0, 0, 0, 0, 0);
  bad("setitimer", IN, SYS_setitimer, 1, ITIMER_VIRTUAL, 0, 0, 0, 0, 0);
  bad("getrusage", OUT, SYS_getrusage, 1, RUSAGE_SELF, 0, 0, 0, 0, 0);
  bad("getrlimit", OUT, SYS_getrlimit, 1, RLIMIT_NOFILE, 0, 0, 0, 0, 0);
  bad("setrlimit", IN, SYS_setrlimit, 1, RLIMIT_CORE, 0, 0, 0, 0, 0);
  bad("getgroups", OUT, SYS_getgroups, 1, 16, 0, 0, 0, 0, 0);
  bad("getlogin", OUT, SYS_getlogin, 0, 0, 64, 0, 0, 0, 0);
  bad("getentropy", OUT, SYS_getentropy, 0, 0, 64, 0, 0, 0, 0);
  bad("sigaction new", IN, SYS_sigaction, 1, SIGUSR1, 0, 0, 0, 0, 0);
  bad("sigaction old", OUT, SYS_sigaction, 2, SIGUSR1, 0, 0, 0, 0, 0);
  bad("sigprocmask new", IN, SYS_sigprocmask, 1, SIG_BLOCK, 0, 0, 0, 0, 0);
  bad("sigprocmask old", OUT, SYS_sigprocmask, 2, SIG_BLOCK, 0, 0, 0, 0, 0);
  bad("pthread_sigmask new", IN, SYS___pthread_sigmask, 1, SIG_BLOCK, 0, 0, 0, 0, 0);
  bad("pthread_sigmask old", OUT, SYS___pthread_sigmask, 2, SIG_BLOCK, 0, 0, 0, 0, 0);
  bad("sigpending", OUT, SYS_sigpending, 0, 0, 0, 0, 0, 0, 0);
  bad("sigaltstack new", IN, SYS_sigaltstack, 0, 0, 0, 0, 0, 0, 0);
  bad("sigaltstack old", OUT, SYS_sigaltstack, 1, 0, 0, 0, 0, 0, 0);
  bad("pipe wait4", OUT, SYS_wait4, 1, -1, 0, WNOHANG, 0, 0, 0);
  bad("socketpair", OUT, SYS_socketpair, 3, AF_UNIX, SOCK_STREAM, 0, 0, 0, 0);
  bad("bind", IN, SYS_bind, 1, udp, 0, 16, 0, 0, 0);
  bad("connect", IN, SYS_connect, 1, udp, 0, 16, 0, 0, 0);
  bad("getsockname", OUT, SYS_getsockname, 1, udp, 0, (long)&(int[1]){16}, 0, 0, 0);
  bad("getsockname length", OUT, SYS_getsockname, 2, udp, G, 0, 0, 0, 0);
  bad("getsockopt", OUT, SYS_getsockopt, 3, udp, SOL_SOCKET, SO_TYPE, 0, (long)&(int[1]){4}, 0);
  bad("getsockopt length", OUT, SYS_getsockopt, 4, udp, SOL_SOCKET, SO_TYPE, G, 0, 0);
  bad("setsockopt", IN, SYS_setsockopt, 3, udp, SOL_SOCKET, SO_REUSEADDR, 0, 4, 0);
  bad("sendmsg", IN, SYS_sendmsg, 1, udp, 0, 0, 0, 0, 0);
  bad("recvmsg", IN, SYS_recvmsg, 1, udp, 0, MSG_DONTWAIT, 0, 0, 0);
  bad("sysctl name", IN, SYS_sysctl, 0, 0, 2, G, 0, 0, 0);
  bad("execve", IN, SYS_execve, 0, 0, 0, 0, 0, 0, 0);
  bad("mincore", OUT, SYS_mincore, 2, G, 16384, 0, 0, 0, 0);
  bad("proc_info", OUT, SYS_proc_info, 4, 2, getpid(), 3, 0, 0, 136);
  bad("csops", OUT, SYS_csops, 2, 0, 0, 0, 4, 0, 0);
  bad("sem_open", IN, SYS_sem_open, 0, 0, 0, 0, 0, 0, 0);
  bad("shm_open", IN, SYS_shm_open, 0, 0, 0, 0, 0, 0, 0);

  // A child does not get the queue.
  REC("kevent changes", "errno %d", call(SYS_kevent, kq, (long)none, 1, 0, 0, 0));
  struct kevent k;
  EV_SET(&k, pipes[0], EVFILT_READ, EV_ADD, 0, 0, 0);
  REC("kevent added", "errno %d", call(SYS_kevent, kq, (long)&k, 1, 0, 0, 0));
  REC("kevent events", "errno %d", call(SYS_kevent, kq, 0, 0, (long)none, 1, 0));

  // Structures that hold pointers of their own.
  struct iovec* v = (struct iovec*)good;
  v[0].iov_base = none;
  v[0].iov_len = 8;
  REC("readv into no access", "errno %d", call(SYS_readv, file, G, 1, 0, 0, 0));
  REC("writev from no access", "errno %d", call(SYS_writev, file, G, 1, 0, 0, 0));
  struct msghdr* h = (struct msghdr*)(good + 512);
  h->msg_iov = (struct iovec*)none;
  h->msg_iovlen = 1;
  REC("sendmsg of no vector", "errno %d", call(SYS_sendmsg, udp, (long)h, 0, 0, 0, 0));
  h->msg_iov = 0;
  h->msg_iovlen = 0;
  h->msg_name = none;
  h->msg_namelen = 16;
  REC("sendmsg to no name", "errno %d", call(SYS_sendmsg, udp, (long)h, 0, 0, 0, 0));
  ABI_END();
  return 0;
}
