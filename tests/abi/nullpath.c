// SPDX-License-Identifier: GPL-3.0-or-later

// A path given as a null pointer is a bad address, one given as "" is not there.
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include "abi.h"

static const char* volatile null_path;  // (so the compiler does not see the null)

#define TRY(name, call) REC(name, "%d errno %d", (errno = 0, (call)), errno)

int main(void) {
  struct stat st;
  TRY("stat null", stat(null_path, &st));
  TRY("lstat null", lstat(null_path, &st));
  TRY("access null", access(null_path, F_OK));
  TRY("open null", open(null_path, O_RDONLY));
  TRY("stat empty", stat("", &st));
  TRY("stat after", stat("/", &st));
  ABI_END();
  return 0;
}
