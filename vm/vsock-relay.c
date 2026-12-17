// SPDX-License-Identifier: GPL-3.0-or-later
// Relays AF_VSOCK stream connections from the host (Carryseed.app) to the service's
// loopback TCP ports in this VM, replacing the Python relay (no interpreter/GIL overhead).
//
// Usage: carryseed-vsock-relay PORT...
// Each connection uses two detached threads (one per direction) with TCP_NODELAY and
// 256 KiB socket buffers so high-bandwidth traffic never stalls low-latency touch/input.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <linux/vm_sockets.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static void tune_socket(int fd, int is_tcp) {
  int buf = 256 * 1024;
  setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, sizeof buf);
  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, sizeof buf);
  if (is_tcp) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  }
}

struct PumpArgs {
  int src;
  int dst;
};

static void* pump_main(void* arg) {
  struct PumpArgs p = *(struct PumpArgs*)arg;
  free(arg);
  uint8_t* buf = malloc(65536);
  if (buf) {
    for (;;) {
      ssize_t n = recv(p.src, buf, 65536, 0);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) break;
      size_t off = 0;
      while (off < (size_t)n) {
        ssize_t w = send(p.dst, buf + off, (size_t)n - off, MSG_NOSIGNAL);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) goto done;
        off += (size_t)w;
      }
    }
  done:
    free(buf);
  }
  shutdown(p.dst, SHUT_WR);
  shutdown(p.src, SHUT_RD);
  return NULL;
}

struct ConnArgs {
  int host_fd;
  uint16_t port;
};

static void* serve_main(void* arg) {
  struct ConnArgs c = *(struct ConnArgs*)arg;
  free(arg);
  int guest_fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (guest_fd < 0) {
    close(c.host_fd);
    return NULL;
  }
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof addr);
  addr.sin_family = AF_INET;
  addr.sin_port = htons(c.port);
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (connect(guest_fd, (struct sockaddr*)&addr, sizeof addr) != 0) {
    close(guest_fd);
    close(c.host_fd);
    return NULL;
  }
  tune_socket(c.host_fd, 0);
  tune_socket(guest_fd, 1);

  struct PumpArgs* a = malloc(sizeof *a);
  struct PumpArgs* b = malloc(sizeof *b);
  if (!a || !b) {
    free(a);
    free(b);
    close(guest_fd);
    close(c.host_fd);
    return NULL;
  }
  a->src = c.host_fd;
  a->dst = guest_fd;
  b->src = guest_fd;
  b->dst = c.host_fd;

  pthread_t t_other;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setstacksize(&attr, 256 * 1024);
  int cr = pthread_create(&t_other, &attr, pump_main, b);
  pthread_attr_destroy(&attr);
  if (cr != 0) {
    free(a);
    free(b);
    close(guest_fd);
    close(c.host_fd);
    return NULL;
  }
  pump_main(a);
  pthread_join(t_other, NULL);
  close(c.host_fd);
  close(guest_fd);
  return NULL;
}

static void* listen_main(void* arg) {
  uint16_t port = (uint16_t)(uintptr_t)arg;
  int ls = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (ls < 0) return NULL;
  int one = 1;
  setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_vm sa;
  memset(&sa, 0, sizeof sa);
  sa.svm_family = AF_VSOCK;
  sa.svm_cid = VMADDR_CID_ANY;
  sa.svm_port = port;
  if (bind(ls, (struct sockaddr*)&sa, sizeof sa) != 0 || listen(ls, 32) != 0) {
    close(ls);
    return NULL;
  }
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  pthread_attr_setstacksize(&attr, 256 * 1024);
  for (;;) {
    int fd = accept4(ls, NULL, NULL, SOCK_CLOEXEC);
    if (fd < 0) {
      if (errno == EINTR) continue;
      usleep(10000);
      continue;
    }
    struct ConnArgs* c = malloc(sizeof *c);
    if (!c) {
      close(fd);
      continue;
    }
    c->host_fd = fd;
    c->port = port;
    pthread_t th;
    if (pthread_create(&th, &attr, serve_main, c) != 0) {
      free(c);
      close(fd);
    }
  }
  return NULL;
}

int main(int argc, char** argv) {
  signal(SIGPIPE, SIG_IGN);
  if (argc < 2) return 2;
  for (int i = 1; i < argc; ++i) {
    long p = strtol(argv[i], NULL, 10);
    if (p <= 0 || p > 65535) continue;
    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 256 * 1024);
    pthread_create(&th, &attr, listen_main, (void*)(uintptr_t)p);
    pthread_attr_destroy(&attr);
  }
  for (;;) pause();
}
