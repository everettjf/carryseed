// SPDX-License-Identifier: GPL-3.0-or-later
// The program tests/devices/check.py pushes to a device and runs there.
#include <stdio.h>
#include <sys/utsname.h>

int main(int argc, char **argv) {
  struct utsname u;
  if (uname(&u) != 0) return 1;
  printf("check-tool %s %s %s\n", u.sysname, u.machine, argc > 1 ? argv[1] : "");
  return 0;
}
