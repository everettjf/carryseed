// SPDX-License-Identifier: GPL-3.0-or-later

// A shared mapping longer than its file, which then grows: what is written shows in the mapping,
// also where the mapping read as zeros past the old end, in the page the file ended in, before.
// CoreSpotlight's index is such a file. Under a kernel whose own pages are 4 KiB the 16 KiB page
// the file ends in is partly past its end.
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#include "abi.h"

#define PAGE 16384
static unsigned char b[4 * PAGE];

static int file(void) {
  const char* dir = getenv("TMPDIR");
  char path[256];
  snprintf(path, sizeof path, "%s/abi-mmapgrow-XXXXXX", dir && *dir ? dir : "/tmp");
  int fd = mkstemp(path);
  if (fd >= 0) unlink(path);
  return fd;
}

// The bytes of the mapping at each 4 KiB of its first two pages.
static void look(const char* key, volatile unsigned char* m, int n) {
  char line[128];
  int k = 0;
  for (int i = 0; i < n; ++i) k += snprintf(line + k, sizeof line - k, "%s%d", i ? " " : "", m[i * 4096 + 100]);
  REC(key, "%s", line);
}

static volatile unsigned char* map(int fd, int prot) {
  void* m = mmap(NULL, 4 * PAGE, prot, MAP_SHARED, fd, 0);
  return m == MAP_FAILED ? NULL : m;
}

int main(void) {
  memset(b, 7, sizeof b);
  int fd = file();
  if (fd < 0 || write(fd, b, 5000) != 5000) return 1;
  volatile unsigned char* m = map(fd, PROT_READ);
  if (!m) return 1;
  // Grown before anything past the end was read.
  pwrite(fd, b, 5000, 5000);
  look("grown by pwrite, unread before", m, 4);
  // And after.
  pwrite(fd, b, 7000, 10000);
  look("grown by pwrite, read before", m, 4);
  // Into the next page, whose rest reads as zeros in turn.
  pwrite(fd, b, 1000, PAGE);
  look("grown into the next page", m, 8);
  lseek(fd, 0, SEEK_END);
  write(fd, b, 5000);
  look("grown by write", m, 8);
  ftruncate(fd, 2 * PAGE);
  pwrite(fd, b, 4096, PAGE + 3 * 4096);
  look("grown by ftruncate, then written", m, 8);
  munmap((void*)m, 4 * PAGE);
  close(fd);

  // Written through the mapping past the end: the file has none of it, the mapping keeps it.
  fd = file();
  write(fd, b, 100);
  volatile unsigned char* w = map(fd, PROT_READ | PROT_WRITE);
  if (!w) return 1;
  w[2 * 4096 + 100] = 9;
  look("written past the end", w, 4);
  REC("the file's size", "%lld", (long long)lseek(fd, 0, SEEK_END));
  munmap((void*)w, 4 * PAGE);
  close(fd);

  // Grown by another process.
  fd = file();
  write(fd, b, 100);
  m = map(fd, PROT_READ);
  if (!m) return 1;
  pid_t pid = fork();
  if (!pid) {
    pwrite(fd, b, 9000, 0);
    _exit(0);
  }
  waitpid(pid, NULL, 0);
  look("grown by another process, unread before", m, 4);
  munmap((void*)m, 4 * PAGE);
  // The place mapped again: nothing of the old mapping comes back as the file grows.
  close(fd);
  ABI_END();
  return 0;
}
