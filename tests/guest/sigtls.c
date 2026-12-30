// SPDX-License-Identifier: GPL-3.0-or-later
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>
// Darwin keeps TPIDRRO_EL0 independent of the saved general registers.
// Both cases also run on XNU: a clobbered x18 and an invalid instruction fetch
// must reach the handler with the original pthread identity.
static pthread_t expected;
static void caught(int sig) { _exit(pthread_self() == expected ? 0 : 1); }
int main(void) {
  for (int i = 0; i < 2; i++) {
    pid_t p = fork();
    if (!p) {
      expected = pthread_self();
      signal(SIGBUS, caught);
      signal(SIGSEGV, caught);
      if (i)
        __asm__ volatile("mov x16, #0x4000\n br x16" ::: "x16");
      else
        __asm__ volatile("mov x18, #0\n ldr x16, [x18]" ::: "x16");
      _exit(2);
    }
    int status = 0;
    if (p < 0 || waitpid(p, &status, 0) != p || status) {
      printf("FAIL %d status=%d\n", i, status);
      return 1;
    }
  }
  puts("PASS sigtls");
}
