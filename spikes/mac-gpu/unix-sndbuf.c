// SPDX-License-Identifier: GPL-3.0-or-later
// How much a Unix stream socket's send buffer costs a large message on macOS, as libkrun's vsock
// ports carry them: a blocking writer, a kqueue-driven non-blocking reader (as libkrun's muxer
// reads), one MSG-byte message and a 1-byte answer a round.
//   xcrun clang -O2 -o /tmp/unix-sndbuf spikes/mac-gpu/unix-sndbuf.c
//   /tmp/unix-sndbuf MSG WRITER-BUF READER-BUF ROUNDS   (0: the system's default)
// A side's BUF sets both its SO_SNDBUF and its SO_RCVBUF.
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static void buffers(int fd, int size) {
  if (size) {
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
  }
}

int main(int argc, char** argv) {
  if (argc != 5) {
    fprintf(stderr, "usage: unix-sndbuf MSG WRITER-BUF READER-BUF ROUNDS\n");
    return 2;
  }
  const size_t size = strtoul(argv[1], NULL, 0);
  const int rounds = atoi(argv[4]);
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return 1;
  buffers(sv[0], atoi(argv[2]));
  buffers(sv[1], atoi(argv[3]));
  char* buf = calloc(1, size > 65536 ? size : 65536);
  if (fork() == 0) {
    int fd = sv[1], kq = kqueue();
    fcntl(fd, F_SETFL, O_NONBLOCK);
    struct kevent ev;
    EV_SET(&ev, fd, EVFILT_READ, EV_ADD, 0, 0, 0);
    kevent(kq, &ev, 1, NULL, 0, NULL);
    long wakeups = 0;
    for (int i = 0; i < rounds; i++) {
      for (size_t got = 0; got < size;) {
        ssize_t n = read(fd, buf, 65536);
        if (n > 0) got += (size_t)n;
        else if (n == 0) _exit(1);
        else kevent(kq, NULL, 0, &ev, 1, NULL), wakeups++;
      }
      while (write(fd, "", 1) != 1) kevent(kq, NULL, 0, &ev, 1, NULL);
    }
    printf("reader wakeups a message: %.1f\n", (double)wakeups / rounds);
    fflush(stdout);
    _exit(0);
  }
  int fd = sv[0];
  uint64_t start = mach_absolute_time();
  for (int i = 0; i < rounds; i++) {
    for (size_t off = 0; off < size;) {
      ssize_t n = write(fd, buf + off, size - off);
      if (n <= 0) return 1;
      off += (size_t)n;
    }
    char answer;
    if (read(fd, &answer, 1) != 1) return 1;
  }
  mach_timebase_info_data_t tb;
  mach_timebase_info(&tb);
  printf("%zu bytes: %.1f us a round trip\n", size,
         (double)(mach_absolute_time() - start) * tb.numer / tb.denom / 1e3 / rounds);
  wait(NULL);
  return 0;
}
