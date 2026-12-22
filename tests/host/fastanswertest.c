// SPDX-License-Identifier: GPL-3.0-or-later

// Host test of the svc trampoline's answers (kernel/entry.S, idroid_fast_svc_entry), driven
// directly with no guest: every call number from -400 to 800 under every NZCV value goes to the
// slow path (a stub here) or is answered with what the slow path answers, the registers the
// guest sees are as it left them, and each gate (answers off, a child to reap, a signal, a
// suspend, assumed credentials, no Proc, no host tid) sends the answered calls to the slow path.
// The offsets are entry.S's TH_*, PROC_* and TH_FAST_MC (the guest pc is at TH_FAST_MC + 264).
//   scripts/test-host.sh (IDROID_TARGET=local)

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <sys/syscall.h>
uint8_t g_need_reap_children, g_sigchld_autoreap, g_fast_answers, g_fast_cred_assumed;
uint32_t g_pending_guest_sigs, g_fast_time_mode;
uint64_t g_fast_time_boot_cnt;
const void* g_fast_proc;
int slow_calls;
void idroid_fast_svc_dispatch(void* th, void* uc) {
  slow_calls++;
  uint64_t* regs = (uint64_t*)((char*)uc + 176 + 8);
  regs[0] = 0x5105;
}
void* idroid_thread_host_for_enter(void) { return 0; }
void idroid_signal_dispatch(int s, void* a, void* b) {}
void call_fast(void* th, uint64_t x16, uint64_t nzcv, uint64_t* out);
static uint8_t* th;
static uint8_t proc[1024];
static int fails;
struct R { uint64_t x0, x1, x15, x16, nzcv, x2, x17; int slow; };
static struct R run(uint64_t x16, uint64_t nzcv) {
  uint64_t out[7];
  int before = slow_calls;
  call_fast(th, x16, nzcv, out);
  struct R r = {out[0], out[1], out[2], out[3], out[4], out[5], out[6], slow_calls != before};
  return r;
}
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } while (0)
int main(void) {
  uint8_t* raw = mmap(0, 1 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  th = (uint8_t*)(((uintptr_t)raw + 0x3ffff) & ~(uintptr_t)0x3ffff);
  memset(th, 0, 4096);
  uint64_t x18, tp; __asm__ volatile("mov %0, x18" : "=r"(x18)); __asm__ volatile("mrs %0, tpidr_el0" : "=r"(tp));
  memcpy(th + 8, &x18, 8); memcpy(th + 48, &tp, 8);
  int32_t tid = 4321; memcpy(th + 40, &tid, 4);
  int32_t pid = 1234, ppid = 77; memcpy(proc + 4, &pid, 4); memcpy(proc + 8, &ppid, 4);
  uint32_t cred[6] = {501, 502, 503, 20, 21, 22}; memcpy(proc + 628, cred, sizeof cred);
  g_fast_proc = proc; g_fast_answers = 1;
  // expected answers
  struct { int64_t n; int fast; uint64_t v; int bsd; } exp[] = {
    {20, 1, 1234, 1}, {39, 1, 77, 1}, {24, 1, 501, 1}, {25, 1, 502, 1}, {47, 1, 20, 1}, {43, 1, 21, 1},
    {372, 1, 4321, 1}, {178, 1, 0, 1}, {179, 1, 0, 1}, {180, 1, 0, 1},
    {-28, 1, 0x103, 0}, {-29, 1, 0x203, 0},
  };
  // every number in -400..800: fast only for the listed ones
  for (int64_t n = -400; n <= 800; ++n) {
    if (n == -3 || n == -4) continue;
    int want = -1;
    for (unsigned k = 0; k < sizeof exp / sizeof exp[0]; ++k) if (exp[k].n == n) want = k;
    for (uint64_t f = 0; f < 16; ++f) {
      uint64_t nz = f << 28;
      struct R r = run((uint64_t)n, nz);
      CHECK(r.x15 == 0x1515 && r.x16 == (uint64_t)n && r.x2 == 0x2222, "n=%lld regs x15=%llx x16=%llx", (long long)n, (unsigned long long)r.x15, (unsigned long long)r.x16);
      if (want < 0) {
        CHECK(r.slow && r.x0 == 0x5105 && r.x1 == 0xbbbb && r.nzcv == nz, "n=%lld should be slow (slow=%d x0=%llx nzcv=%llx)", (long long)n, r.slow, (unsigned long long)r.x0, (unsigned long long)r.nzcv);
      } else if (exp[want].bsd) {
        CHECK(!r.slow && r.x0 == exp[want].v && r.x1 == 0 && r.nzcv == (nz & ~(1ull << 29)), "n=%lld fast bsd x0=%llx x1=%llx nzcv=%llx in=%llx slow=%d", (long long)n, (unsigned long long)r.x0, (unsigned long long)r.x1, (unsigned long long)r.nzcv, (unsigned long long)nz, r.slow);
      } else {
        CHECK(!r.slow && r.x0 == exp[want].v && r.x1 == 0xbbbb && r.nzcv == nz, "n=%lld fast mach x0=%llx x1=%llx nzcv=%llx", (long long)n, (unsigned long long)r.x0, (unsigned long long)r.x1, (unsigned long long)r.nzcv);
      }
    }
  }
  // odd encodings: slow
  uint64_t odd[] = {0x100000014ull, 0x8000000000000014ull, 0xFFFFFFE4ull, 0xFFFFFFE3ull, 0x80000000ull, 0x7FFFFFFFFFFFFFFFull, 373, 0xFFFFFFFF00000014ull};
  for (unsigned k = 0; k < sizeof odd / sizeof odd[0]; ++k) {
    struct R r = run(odd[k], 0);
    CHECK(r.slow, "odd %llx should be slow", (unsigned long long)odd[k]);
  }
  // time traps: mode 0 -> slow; mode 1 -> fast; w16-only encodings
  g_fast_time_mode = 0;
  CHECK(run((uint64_t)-3, 0).slow, "time mode 0 slow");
  g_fast_time_mode = 1;
  uint64_t encs[] = {(uint64_t)-3, (uint64_t)-4, 0xFFFFFFFDull, 0xFFFFFFFCull};
  for (unsigned k = 0; k < 4; ++k) { struct R r = run(encs[k], 0xF0000000ull); CHECK(!r.slow && r.nzcv == 0xF0000000ull && r.x1 == 0xbbbb, "time %llx fast", (unsigned long long)encs[k]); }
  // gates
  #define GATE(name, set, clr) do { set; for (unsigned k = 0; k < sizeof exp / sizeof exp[0]; ++k) { struct R r = run((uint64_t)exp[k].n, 0); CHECK(r.slow, "gate %s n=%lld should be slow", name, (long long)exp[k].n); } clr; } while (0)
  GATE("answers off", g_fast_answers = 0, g_fast_answers = 1);
  GATE("reap", g_need_reap_children = 1, g_need_reap_children = 0);
  GATE("autoreap", g_sigchld_autoreap = 1, g_sigchld_autoreap = 0);
  GATE("guest sigs", g_pending_guest_sigs = 4, g_pending_guest_sigs = 0);
  GATE("thread sigs", (*(uint32_t*)(th + 80) = 1, *(uint32_t*)(th + 84) = 1), (*(uint32_t*)(th + 80) = 0, *(uint32_t*)(th + 84) = 0));
  GATE("suspend", *(int32_t*)(th + 88) = 1, *(int32_t*)(th + 88) = 0);
  g_fast_cred_assumed = 1;
  { int64_t c[] = {24, 25, 47, 43}; for (int k = 0; k < 4; ++k) CHECK(run(c[k], 0).slow, "assumed cred %lld slow", (long long)c[k]);
    CHECK(!run(20, 0).slow && !run(39, 0).slow, "assumed: pid still fast"); }
  g_fast_cred_assumed = 0;
  g_fast_proc = 0;
  { int64_t c[] = {20, 39, 24, 25, 47, 43}; for (int k = 0; k < 6; ++k) CHECK(run(c[k], 0).slow, "no proc %lld slow", (long long)c[k]); }
  g_fast_proc = proc;
  *(int32_t*)(th + 40) = 0; CHECK(run(372, 0).slow, "tid 0 slow"); *(int32_t*)(th + 40) = 4321;
  if (fails) {
    printf("fastanswertest: %d failed (%d slow calls)\n", fails, slow_calls);
    return 1;
  }
  printf("fastanswertest: all ok (%d slow calls)\n", slow_calls);
  return 0;
}
