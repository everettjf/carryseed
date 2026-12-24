// SPDX-License-Identifier: GPL-3.0-or-later

// sendfile: from a file to a connected stream socket; what it counts, what it refuses and with
// which errno, and that the file's own offset stays.
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/uio.h>

#include "abi.h"

static int in, pair[2];

static void send_it(const char* key, int fd, int s, off_t at, off_t len, struct sf_hdtr* h, int flags) {
  errno = 0;
  int r = sendfile(fd, s, at, &len, h, flags);
  int err = errno;
  char got[4096] = {0};
  ssize_t n = recv(pair[1], got, sizeof got, MSG_DONTWAIT);
  REC(key, "r=%d errno=%d len=%lld, received %zd \"%.24s\"", r, r ? err : 0, (long long)len, n, n > 0 ? got : "");
}

int main(void) {
  const char* tmp = getenv("TMPDIR");
  char path[1024];
  snprintf(path, sizeof path, "%s/abi-sendfile.XXXXXX", tmp && *tmp ? tmp : "/tmp");
  in = mkstemp(path);
  write(in, "0123456789abcdef", 16);
  lseek(in, 3, SEEK_SET);
  socketpair(AF_UNIX, SOCK_STREAM, 0, pair);
  send_it("all of it", in, pair[0], 0, 0, 0, 0);
  send_it("from 4", in, pair[0], 4, 0, 0, 0);
  send_it("5 from 4", in, pair[0], 4, 5, 0, 0);
  send_it("more than there is", in, pair[0], 0, 100, 0, 0);
  send_it("from past the end", in, pair[0], 20, 0, 0, 0);
  REC("the offset", "%lld", (long long)lseek(in, 0, SEEK_CUR));
  struct iovec head = {"<<", 2}, tail = {">>", 2};
  struct sf_hdtr h = {&head, 1, &tail, 1};
  send_it("with both ends", in, pair[0], 0, 0, &h, 0);
  send_it("6 with both ends", in, pair[0], 0, 6, &h, 0);
  send_it("1 with both ends", in, pair[0], 0, 1, &h, 0);
  h.hdr_cnt = 0;
  send_it("a head of none", in, pair[0], 0, 0, &h, 0);
  send_it("before the start", in, pair[0], -1, 0, 0, 0);
  send_it("flags", in, pair[0], 0, 0, 0, 1);
  send_it("to a file", in, in, 0, 0, 0, 0);
  send_it("from a socket", pair[0], pair[0], 0, 0, 0, 0);
  int dir = open("/", O_RDONLY), out = open(path, O_WRONLY), alone = socket(AF_INET, SOCK_STREAM, 0);
  int dgram = socket(AF_INET, SOCK_DGRAM, 0);
  send_it("from a directory", dir, pair[0], 0, 0, 0, 0);
  send_it("from a file for writing", out, pair[0], 0, 0, 0, 0);
  send_it("to a socket of no one", in, alone, 0, 0, 0, 0);
  send_it("to a datagram socket", in, dgram, 0, 0, 0, 0);
  send_it("to nothing", in, 999, 0, 0, 0, 0);
  send_it("from nothing", 999, pair[0], 0, 0, 0, 0);
  errno = 0;
  int r = sendfile(in, pair[0], 0, 0, 0, 0);
  REC("no count", "r=%d errno=%d", r, errno);
  unlink(path);
  ABI_END();
  return 0;
}
