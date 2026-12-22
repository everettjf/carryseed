// SPDX-License-Identifier: GPL-3.0-or-later

// Socket options that are read back: SO_NOSIGPIPE, the receive timeout, the type; and a
// closed descriptor.
#include <errno.h>
#include <netinet/in.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>

#include "abi.h"

static void get_int(const char* key, int fd, int opt) {
  int value = 0x5a5a5a5a;
  socklen_t len = sizeof value;
  errno = 0;
  int r = getsockopt(fd, SOL_SOCKET, opt, &value, &len);
  if (r) REC(key, "r=%d errno=%d", r, errno);
  else REC(key, "r=0 len=%u value=%d", len, value);
}

static void set_int(const char* key, int fd, int opt, int value) {
  errno = 0;
  int r = setsockopt(fd, SOL_SOCKET, opt, &value, sizeof value);
  REC(key, "r=%d errno=%d", r, r ? errno : 0);
}

int main(void) {
  int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  get_int("NOSIGPIPE of a new socket", fd, SO_NOSIGPIPE);
  set_int("set NOSIGPIPE 0", fd, SO_NOSIGPIPE, 0);
  get_int("NOSIGPIPE after 0", fd, SO_NOSIGPIPE);
  set_int("set NOSIGPIPE 1", fd, SO_NOSIGPIPE, 1);
  get_int("NOSIGPIPE after 1", fd, SO_NOSIGPIPE);
  set_int("set NOSIGPIPE 5", fd, SO_NOSIGPIPE, 5);
  get_int("NOSIGPIPE after 5", fd, SO_NOSIGPIPE);
  set_int("set NOSIGPIPE 0 again", fd, SO_NOSIGPIPE, 0);
  get_int("NOSIGPIPE after 0 again", fd, SO_NOSIGPIPE);
  get_int("TYPE of a datagram socket", fd, SO_TYPE);
  get_int("ERROR of a new socket", fd, SO_ERROR);

  // SO_TRAFFIC_CLASS and other private options of Darwin's network policy, by their numbers (bsd/sys/
  // socket_private.h has the names): what the frameworks set on every connection.
  const int classes[] = {0, 1, 100, 200, 300, 400, 500, 600, 700, 800, 900, 50, 1000, -1};
  for (unsigned i = 0; i < sizeof classes / sizeof *classes; ++i) {
    char key[40];
    snprintf(key, sizeof key, "set TRAFFIC_CLASS %d", classes[i]);
    set_int(key, fd, 0x1086, classes[i]);
  }
  const int policies[] = {0x1126, 0x1137, 0x10000, 0x20000};
  for (unsigned i = 0; i < sizeof policies / sizeof *policies; ++i) {
    char key[40];
    snprintf(key, sizeof key, "%#x of a new socket", policies[i]);
    get_int(key, fd, policies[i]);
    snprintf(key, sizeof key, "set %#x", policies[i]);
    set_int(key, fd, policies[i], 1);
  }
  int on = 1;
  errno = 0;
  int df = setsockopt(fd, IPPROTO_IP, IP_DONTFRAG, &on, sizeof on);
  REC("set DONTFRAG", "r=%d errno=%d", df, df ? errno : 0);

  // The timeout as a timeval whose padding is not zero (a time every tick length holds).
  struct timeval tv;
  memset(&tv, 0xaa, sizeof tv);
  tv.tv_sec = 1;
  tv.tv_usec = 500000;
  errno = 0;
  int r = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
  REC("set RCVTIMEO", "r=%d errno=%d", r, r ? errno : 0);
  struct timeval got = {0, 0};
  socklen_t len = sizeof got;
  r = getsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &got, &len);
  REC("RCVTIMEO", "r=%d len=%u sec=%lld usec=%d", r, len, (long long)got.tv_sec, (int)got.tv_usec);
  errno = 0;
  r = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, 4);
  REC("set RCVTIMEO, 4 bytes", "r=%d errno=%d", r, r ? errno : 0);

  close(fd);
  get_int("ERROR of a closed descriptor", fd, SO_ERROR);
  set_int("set NOSIGPIPE on a closed descriptor", fd, SO_NOSIGPIPE, 1);
  ABI_END();
  return 0;
}
