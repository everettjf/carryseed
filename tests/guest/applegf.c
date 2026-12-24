// SPDX-License-Identifier: GPL-3.0-or-later
// Two vector instructions of Apple's own that a virtual machine does not have (kernel/isa_compat.cpp,
// apple_gf). The answers are a Mac's processor's.
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define OP(name, word)                                                                   \
  __attribute__((noinline)) static void name(uint64_t d[2], const uint64_t m[2]) {        \
    __asm__ volatile("ldr q0, [%0]\n ldr q22, [%1]\n .long " word "\n str q0, [%0]\n"      \
                     : : "r"(d), "r"(m) : "v0", "v22", "memory");                         \
  }
OP(affine, "0x00201ac0")
OP(multiply, "0x00201ec0")

int main(void) {
  static const uint64_t in[2] = {0x0123456789abcdefull, 0xfedcba9876543210ull};
  static const uint64_t by[2] = {0xb1fd68125aa10d84ull, 0x8040201008040201ull};
  static const uint64_t want[2][2] = {{0x635cb78896a9427dull, 0x7f3b5d196e2a4c08ull}, {0xb18e96e45ed1e62cull, 0xe5a7aa439d4b6410ull}};
  int bad = 0;
  for (int i = 0; i < 2; i++) {
    uint64_t d[2];
    memcpy(d, in, sizeof d);
    (i ? multiply : affine)(d, by);
    int ok = memcmp(d, want[i], sizeof d) == 0;
    printf("%s: %016llx %016llx %s\n", i ? "multiply" : "affine", d[0], d[1], ok ? "ok" : "WRONG");
    bad += !ok;
  }
  printf(bad ? "FAILED\n" : "done\n");
  return bad != 0;
}
