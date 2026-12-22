// SPDX-License-Identifier: GPL-3.0-or-later

// XNU sys/proc_info_private.h: PIDORIGINATORINFO (10): the uuid (1), background state (2), and
// pid with uuid (3) of the process this one works for, in a process that adopted no voucher.
#include <errno.h>
#include <stdint.h>
#include <unistd.h>

#include "abi.h"

extern int __proc_info(int, int, int, uint64_t, void*, int);

static void one(const char* key, int pid, int flavor, int size) {
  uint32_t out[8] = {7};
  int r = __proc_info(10, pid, flavor, 0, out, size);
  REC(key, "r=%d errno=%d first=%u", r, r < 0 ? errno : 0, out[0]);
}

int main(void) {
  one("uuid", 0, 1, 16);
  one("uuid short", 0, 1, 15);
  one("background", 0, 2, 4);
  one("background self", getpid(), 2, 4);
  one("background larger", 0, 2, 32);
  one("background short", 0, 2, 3);
  one("background other", 1, 2, 4);
  one("pid and uuid", 0, 3, 48);
  one("pid and uuid short", 0, 3, 47);
  one("bad flavor", 0, 0, 32);
  one("bad flavor 4", 0, 4, 32);
  int r = __proc_info(10, 0, 2, 0, 0, 4);
  REC("no buffer", "r=%d errno=%d", r, r < 0 ? errno : 0);
  ABI_END();
  return 0;
}
