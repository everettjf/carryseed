// SPDX-License-Identifier: GPL-3.0-or-later
//
// carryseed-gdb PID PORT [wait]: a debugger's server for one iOS process, for the lldb of a Mac.
// PID is the VM's; PORT 0 takes a free one. With "wait" the process is one that is held before
// its first instruction. Prints "listening PORT" once the process stands, or "error: WHY".
//
// An iOS process is a Linux process here, so this is an ordinary Linux ptrace debugger that
// speaks the GDB remote protocol, with lldb's extensions, as Apple's debugserver does on a
// device (written from the protocol's documents: the GDB manual, and lldb's
// docs/resources/lldbgdbremote.md). What is particular to iOS processes in ikernel:
//
//  - A thread's registers are iOS's only while it runs iOS code. In a system call it runs
//    ikernel's, and its iOS registers are in the frame ThreadHost::in_call points to. The
//    threads and their ThreadHosts are found through ikernel's DebugInfo (kernel/debuginfo.h).
//  - ikernel gets signals of its own all the time (SIGSYS for a system call, SIGSEGV and SIGBUS
//    for memory it fills in late, ...). They are handed on unseen. A fault that is the program's
//    ikernel announces itself, with a brk (kDebugBrk), before it does anything about it.
//  - A thread stopped inside ikernel could hold a lock every process of the device waits for:
//    a thread there is stopped only while it waits in the host's kernel.
//  - ikernel's own threads are not iOS's: they are neither listed nor stopped.

#include "debuginfo.h"
#include "signals.h"

#include <arpa/inet.h>
#include <cerrno>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <elf.h>
#include <fcntl.h>
#include <map>
#include <netinet/tcp.h>
#include <poll.h>
#include <set>
#include <string>
#include <sys/ptrace.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <unistd.h>
#include <vector>

using idroid::DebugInfo;
using idroid::ThreadHost;

namespace {

constexpr uint64_t kGuestLo = 0x100000000ull;
constexpr uint32_t kBrk0 = 0xD4200000;

struct Regs {  // what NT_PRSTATUS holds on arm64
  uint64_t x[31], sp, pc, pstate;
};
struct Vectors {  // NT_PRFPREG
  __uint128_t v[32];
  uint32_t fpsr, fpcr, pad[2];
};

struct Thread {
  int tid = 0;
  bool stopped = false;    // in a ptrace stop
  bool fresh = false;      // new: its first stop is the kernel's own
  uint64_t host = 0;       // its ThreadHost, 0: one of ikernel's own threads
  int deliver = 0;         // the signal held back, given to it as it goes on
  // Why it stopped, for the debugger ("" for one stopped with the others).
  std::string reason;
  int signal = 0;          // Darwin's number
};

int g_pid, g_mem = -1, g_sock = -1, g_signals = -1;
uint64_t g_info_at;        // where DebugInfo is in the process
uint64_t g_image_lo, g_image_hi;  // ikernel's own code
std::map<int, Thread> g_threads;
std::map<uint64_t, uint32_t> g_breaks;  // address -> the instruction there
std::string g_exit;        // the packet that says it ended
int g_current = 0;         // the thread the last stop is about
int g_for_regs = 0;        // Hg
bool g_noack = false, g_debug = false;

void note(const char* f, ...) {
  if (!g_debug) return;
  va_list a;
  va_start(a, f);
  vfprintf(stderr, f, a);
  va_end(a);
  fputc('\n', stderr);
}

// ---- Memory ----

size_t peek(uint64_t at, void* out, size_t n) {
  size_t done = 0;
  while (done < n) {
    ssize_t r = pread(g_mem, static_cast<char*>(out) + done, n - done, static_cast<off_t>(at + done));
    if (r <= 0) {
      // (Up to the end of what is mapped.)
      size_t page = 4096 - ((at + done) & 4095);
      if (n - done <= page) break;
      r = pread(g_mem, static_cast<char*>(out) + done, page, static_cast<off_t>(at + done));
      if (r <= 0) break;
    }
    done += static_cast<size_t>(r);
  }
  return done;
}
bool poke(uint64_t at, const void* in, size_t n) {
  return pwrite(g_mem, in, n, static_cast<off_t>(at)) == static_cast<ssize_t>(n);
}
template <typename T> T peek(uint64_t at) {
  T v{};
  peek(at, &v, sizeof v);
  return v;
}
std::string peek_string(uint64_t at) {
  std::string s;
  char part[256];
  while (at && s.size() < 4096) {
    size_t n = peek(at, part, sizeof part - (at % 256 ? at % 256 : 0));
    if (!n) break;
    size_t len = strnlen(part, n);
    s.append(part, len);
    if (len < n) break;
    at += n;
  }
  return s;
}

// The program's memory as it is without the breakpoints put there.
size_t read_plain(uint64_t at, uint8_t* out, size_t n) {
  n = peek(at, out, n);
  for (auto it = g_breaks.lower_bound(at >= 3 ? at - 3 : 0); it != g_breaks.end() && it->first < at + n; ++it)
    for (int i = 0; i < 4; ++i)
      if (it->first + i >= at && it->first + i < at + n) out[it->first + i - at] = static_cast<uint8_t>(it->second >> (8 * i));
  return n;
}

struct Region { uint64_t lo, hi; std::string perms, name; uint64_t offset; };
std::vector<Region> regions() {
  std::vector<Region> all;
  char path[64], line[4600];
  snprintf(path, sizeof path, "/proc/%d/maps", g_pid);
  FILE* f = fopen(path, "re");
  if (!f) return all;
  while (fgets(line, sizeof line, f)) {
    unsigned long long lo, hi, off;
    char perms[8];
    int at = 0;
    if (sscanf(line, "%llx-%llx %7s %llx %*s %*s %n", &lo, &hi, perms, &off, &at) < 4) continue;
    std::string name = at ? line + at : "";
    while (!name.empty() && (name.back() == '\n' || name.back() == ' ')) name.pop_back();
    all.push_back({lo, hi, perms, name, off});
  }
  fclose(f);
  return all;
}

bool in_guest(uint64_t a) { return a >= kGuestLo && !(a >= g_image_lo && a < g_image_hi) && a < peek<uint64_t>(g_info_at + offsetof(DebugInfo, guest_hi)); }

// ---- Registers ----

bool get_set(int tid, int which, void* data, size_t n) {
  iovec v{data, n};
  return ptrace(PTRACE_GETREGSET, tid, which, &v) == 0;
}
bool put_set(int tid, int which, void* data, size_t n) {
  iovec v{data, n};
  return ptrace(PTRACE_SETREGSET, tid, which, &v) == 0;
}

// The frame a thread's iOS registers are in while it is not in iOS code; 0: they are its own.
uint64_t frame_of(const Thread& t, const Regs& own) {
  if (in_guest(own.pc) || !t.host) return 0;
  return peek<uint64_t>(t.host + offsetof(ThreadHost, in_call));
}
constexpr size_t kMc = offsetof(ucontext_t, uc_mcontext);

bool registers(const Thread& t, Regs* r) {
  if (!get_set(t.tid, NT_PRSTATUS, r, sizeof *r)) return false;
  if (uint64_t uc = frame_of(t, *r)) {
    Regs g;
    if (peek(uc + kMc + offsetof(mcontext_t, regs), &g, sizeof g) != sizeof g) return false;  // (regs, sp, pc, pstate, as here)
    *r = g;
  }
  return true;
}
bool set_registers(const Thread& t, const Regs& r) {
  Regs own;
  if (!get_set(t.tid, NT_PRSTATUS, &own, sizeof own)) return false;
  if (uint64_t uc = frame_of(t, own)) return poke(uc + kMc + offsetof(mcontext_t, regs), &r, sizeof r);
  own = r;
  return put_set(t.tid, NT_PRSTATUS, &own, sizeof own);
}
bool vectors(const Thread& t, Vectors* v) {
  // (In a system call the callee-saved halves alone are the program's to expect; the rest is ikernel's.)
  return get_set(t.tid, NT_PRFPREG, v, sizeof *v);
}
bool set_vectors(const Thread& t, Vectors v) { return put_set(t.tid, NT_PRFPREG, &v, sizeof v); }

// ---- Threads ----

// Which of the process's threads are iOS's: from ikernel's table.
void know_threads() {
  std::vector<uint64_t> live(DebugInfo::kMaxThreads);
  peek(peek<uint64_t>(g_info_at + offsetof(DebugInfo, threads)), live.data(), live.size() * 8);
  for (auto& [tid, t] : g_threads) t.host = 0;
  for (uint64_t th : live) {
    if (!th || peek<uint64_t>(th) != ThreadHost::kMagic) continue;
    auto it = g_threads.find(peek<int32_t>(th + offsetof(ThreadHost, host_tid)));
    if (it != g_threads.end()) it->second.host = th;
  }
}

void go(Thread& t, int how = PTRACE_CONT) {
  int sig = t.deliver;
  t.deliver = 0;
  t.reason.clear();
  t.signal = 0;
  t.stopped = false;
  if (ptrace(static_cast<__ptrace_request>(how), t.tid, nullptr, sig) != 0) note("go %d: %s", t.tid, strerror(errno));
}

int darwin_signal(int s) {
  switch (s) {
    case SIGBUS: return 10;
    case SIGSYS: return 12;
    case SIGSTOP: return 17;
    case SIGCHLD: return 20;
    case SIGUSR1: return 30;
    case SIGUSR2: return 31;
    default: return s;
  }
}

bool step_pending = false;  // a PTRACE_SINGLESTEP is under way (its trap is step()'s)

// What a wait said. Returns true when the debugger is to hear of it (the thread stays stopped).
bool took(int tid, int status) {
  auto it = g_threads.find(tid);
  if (WIFEXITED(status) || WIFSIGNALED(status)) {
    if (it != g_threads.end()) g_threads.erase(it);
    if (tid != g_pid) return false;
    char b[16];
    snprintf(b, sizeof b, WIFEXITED(status) ? "W%02x" : "X%02x", WIFEXITED(status) ? WEXITSTATUS(status) : darwin_signal(WTERMSIG(status)));
    g_exit = b;
    return true;
  }
  if (!WIFSTOPPED(status)) return false;
  if (it == g_threads.end()) {
    Thread t;
    t.tid = tid;
    t.fresh = true;
    it = g_threads.emplace(tid, t).first;
  }
  Thread& t = it->second;
  t.stopped = true;
  const int sig = WSTOPSIG(status), event = status >> 16;
  if (event == PTRACE_EVENT_CLONE) {
    unsigned long born = 0;
    ptrace(PTRACE_GETEVENTMSG, tid, nullptr, &born);
    if (born && !g_threads.count(static_cast<int>(born))) {
      Thread n;
      n.tid = static_cast<int>(born);
      n.fresh = true;
      g_threads.emplace(n.tid, n);
    }
    return false;
  }
  if (event == PTRACE_EVENT_STOP) {
    t.fresh = false;
    return false;
  }
  if (event) return false;
  if (sig == SIGTRAP) {
    Regs own;
    if (!get_set(tid, NT_PRSTATUS, &own, sizeof own)) return false;
    siginfo_t si{};
    ptrace(PTRACE_GETSIGINFO, tid, nullptr, &si);
    if (si.si_code == TRAP_TRACE || si.si_code == TRAP_HWBKPT) {
      t.reason = "trace";
      t.signal = 5;
      return true;
    }
    const uint32_t insn = peek<uint32_t>(own.pc);
    if (g_breaks.count(own.pc)) {
      t.reason = "breakpoint";
      t.signal = 5;
      return true;
    }
    if (own.pc >= g_image_lo && own.pc < g_image_hi && insn == DebugInfo::kDebugBrk) {
      // ikernel says that the program faulted (or ends by a signal): x0 Darwin's signal,
      // x1 the Mach exception (0: none), x2 and x3 its codes.
      own.pc += 4;
      put_set(tid, NT_PRSTATUS, &own, sizeof own);
      t.signal = static_cast<int>(own.x[0]);
      t.reason = "signal";
      if (own.x[1]) {
        char b[128];
        snprintf(b, sizeof b, "metype:%llx;mecount:2;medata:%llx;medata:%llx", (unsigned long long)own.x[1],
                 (unsigned long long)own.x[2], (unsigned long long)own.x[3]);
        t.reason = b;
      }
      return true;
    }
    if (in_guest(own.pc) && (insn & 0xFFE0001F) == kBrk0 && ((insn >> 5) & 0xFFF0) != 0x7D0) {
      // A brk of the program's own: Swift's and libdispatch's way to stop on an error.
      char b[96];
      snprintf(b, sizeof b, "metype:6;mecount:2;medata:1;medata:%llx", (unsigned long long)own.pc);
      t.reason = b;
      t.signal = 5;
      t.deliver = SIGTRAP;
      return true;
    }
  }
  t.deliver = sig;
  return false;
}

// Takes what waits there; true when something is for the debugger. all: threads that need not
// stay stopped go on.
bool reap(bool resume) {
  bool told = false;
  while (true) {
    int status = 0;
    int tid = waitpid(-1, &status, WNOHANG | __WALL);
    if (tid <= 0) return told;
    if (took(tid, status)) {
      told = true;
      if (!g_exit.empty()) return true;
      g_current = tid;
      continue;
    }
    auto it = g_threads.find(tid);
    if (it != g_threads.end() && it->second.stopped && (resume || !it->second.host)) go(it->second);
  }
}

bool waits_in_host(int tid, const Regs& own) {
  // At a system call that waits: one interrupted by the stop is made again afterwards.
  uint32_t before = peek<uint32_t>(own.pc - 4);
  if (before != 0xD4000001 && peek<uint32_t>(own.pc) != 0xD4000001) return false;
  switch (own.x[8]) {
    case 22: case 72: case 73: case 98: case 101: case 115: case 137: case 63: case 65: case 202: case 207: case 212:
    case 242: case 260: case 95: case 422: case 441: case 449: case 133: case 29: case 128: return true;
    default: return false;
  }
}

// Stops every iOS thread of the process, each where it can stand (see the top).
void stop_all() {
  for (int round = 0; round < 4000 && g_exit.empty(); ++round) {
    reap(false);
    know_threads();
    bool moving = false;
    for (auto& [tid, t] : g_threads) {
      if (t.stopped) {
        if (!t.host) continue;
        Regs own;
        if (!t.reason.empty() || !get_set(tid, NT_PRSTATUS, &own, sizeof own)) continue;
        if (in_guest(own.pc) || waits_in_host(tid, own) || round > 3000) continue;
        go(t);
      } else if (!t.host) {
        continue;
      } else {
        ptrace(PTRACE_INTERRUPT, tid, nullptr, nullptr);
      }
      moving = true;
    }
    if (!moving) break;
    usleep(round < 20 ? 100 : 1000);
  }
  // ikernel's own threads go on.
  for (auto& [tid, t] : g_threads)
    if (t.stopped && !t.host) go(t);
}

bool set_break(uint64_t at) {
  if (g_breaks.count(at)) return true;
  uint32_t was;
  if (peek(at, &was, 4) != 4 || !poke(at, &kBrk0, 4)) return false;
  g_breaks[at] = was;
  return true;
}
void clear_break(uint64_t at) {
  auto it = g_breaks.find(at);
  if (it == g_breaks.end()) return;
  uint32_t was = it->second;
  g_breaks.erase(it);
  poke(at, &was, 4);
}

// Waits until a thread stops again; false when the process ended or the time is over. What the
// other threads do meanwhile stays held.
bool wait_thread(int tid, int ms) {
  for (int waited = 0;; ) {
    int status = 0;
    int got = waitpid(tid, &status, WNOHANG | __WALL);
    if (got == tid) {
      took(tid, status);
      return g_exit.empty() && g_threads.count(tid);
    }
    if (got < 0 && errno != EINTR) return false;
    // (The process's first thread is told of the end of the process.)
    if (ms >= 0 && waited >= ms * 1000) return false;
    usleep(50);
    waited += 50;
    if (waited % 5000 == 0) {
      pollfd p{g_sock, POLLIN, 0};
      if (poll(&p, 1, 0) > 0) return false;  // the debugger has something to say: ^C
    }
  }
}

// Runs a thread until it is at `until` in iOS code (a call it is in has ended).
bool run_to(int tid, uint64_t until) {
  const bool ours = !g_breaks.count(until);
  if (ours && !set_break(until)) return false;
  bool there = false;
  while (true) {
    go(g_threads[tid]);
    if (!wait_thread(tid, -1)) break;
    Thread& t = g_threads[tid];
    if (t.reason.empty()) continue;  // a signal of ikernel's
    there = t.reason == "breakpoint";
    break;
  }
  if (ours) clear_break(until);
  return there;
}

// One instruction of a thread, the others standing still. A system call is one.
void step(int tid) {
  Thread& t = g_threads[tid];
  Regs r;
  if (!registers(t, &r)) return;
  Regs own;
  get_set(tid, NT_PRSTATUS, &own, sizeof own);
  const uint64_t from = r.pc;
  bool done = false;
  uint32_t under = 0;
  const bool here = g_breaks.count(from);
  if (here) under = g_breaks[from], clear_break(from);
  (void)under;
  if (!in_guest(own.pc)) {
    done = run_to(tid, from);  // in a call: what follows it is where it stands already
  } else {
    while (true) {
      go(g_threads[tid], PTRACE_SINGLESTEP);
      if (!wait_thread(tid, 10000)) break;
      Thread& now = g_threads[tid];
      if (now.reason.empty()) {
        if (now.deliver == SIGSYS) {  // the svc itself: over once the call has returned
          done = run_to(tid, from + 4);
          break;
        }
        // Another signal of ikernel's came first: let it have it, then step.
        if (!run_to(tid, from)) break;
        continue;
      }
      if (now.reason != "trace") return;  // (a fault: told as it is)
      get_set(tid, NT_PRSTATUS, &own, sizeof own);
      if (!in_guest(own.pc) && own.pc >= g_image_lo && own.pc < g_image_hi) {
        done = run_to(tid, from + 4);  // the way into ikernel its rewritten svc takes
        break;
      }
      done = true;
      break;
    }
  }
  if (here) set_break(from);
  auto it = g_threads.find(tid);
  if (it == g_threads.end()) return;
  if (!it->second.stopped) {
    ptrace(PTRACE_INTERRUPT, tid, nullptr, nullptr);
    wait_thread(tid, 1000);
  }
  if (done) it->second.reason = "trace", it->second.signal = 5;
  else if (it->second.reason.empty()) it->second.reason = "signal", it->second.signal = 17;
}

// ---- Packets ----

const char* kHex = "0123456789abcdef";
std::string hex(const void* p, size_t n) {
  std::string s;
  for (size_t i = 0; i < n; ++i) {
    uint8_t b = static_cast<const uint8_t*>(p)[i];
    s += kHex[b >> 4];
    s += kHex[b & 15];
  }
  return s;
}
std::string hex(const std::string& s) { return hex(s.data(), s.size()); }
int digit(char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1; }
std::string unhex(const std::string& s) {
  std::string r;
  for (size_t i = 0; i + 1 < s.size(); i += 2) r += static_cast<char>(digit(s[i]) << 4 | digit(s[i + 1]));
  return r;
}
std::string print(const char* f, ...) {
  char b[1024];
  va_list a;
  va_start(a, f);
  vsnprintf(b, sizeof b, f, a);
  va_end(a);
  return b;
}

void send_all(const std::string& s) {
  size_t at = 0;
  while (at < s.size()) {
    ssize_t n = send(g_sock, s.data() + at, s.size() - at, MSG_NOSIGNAL);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return;
    at += static_cast<size_t>(n);
  }
}
void reply(const std::string& raw, bool binary = false) {
  std::string body;
  if (binary) {
    for (char c : raw) {
      if (c == '#' || c == '$' || c == '}' || c == '*') body += '}', body += static_cast<char>(c ^ 0x20);
      else body += c;
    }
  } else {
    body = raw;
  }
  uint8_t sum = 0;
  for (char c : body) sum += static_cast<uint8_t>(c);
  note("-> %.200s", body.c_str());
  send_all("$" + body + "#" + hex(&sum, 1));
}

// Waits for something to read at fd, and takes meanwhile what becomes of the process: one that
// is killed while it stands (iOS ended it, or it was installed anew) is gone only once its
// debugger has seen it. False: the time is over (ms), or the process ended and nobody listens.
bool readable(int fd, int ms) {
  for (int waited = 0;;) {
    pollfd p[2] = {{fd, POLLIN, 0}, {g_signals, POLLIN, 0}};
    poll(p, 2, 500);
    if (p[0].revents) return true;
    signalfd_siginfo s;
    while (read(g_signals, &s, sizeof s) > 0) {}
    if (g_exit.empty()) reap(false);
    if (ms >= 0 && (!g_exit.empty() || (waited += 500) >= ms)) return false;
  }
}

std::string g_in;
bool g_break_in = false;
// The next packet, waiting for it; "" at the end of the connection.
bool packet(std::string* out) {
  while (true) {
    while (!g_in.empty() && g_in[0] != '$') {
      if (g_in[0] == 3) g_break_in = true;
      g_in.erase(0, 1);
    }
    size_t end = g_in.find('#');
    if (end != std::string::npos && g_in.size() >= end + 3) {
      std::string body = g_in.substr(1, end - 1);
      g_in.erase(0, end + 3);
      if (!g_noack) send_all("+");
      out->clear();
      for (size_t i = 0; i < body.size(); ++i)
        if (body[i] == '}' && i + 1 < body.size()) *out += static_cast<char>(body[++i] ^ 0x20);
        else *out += body[i];
      return true;
    }
    char b[65536];
    readable(g_sock, -1);
    ssize_t n = recv(g_sock, b, sizeof b, 0);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return false;
    g_in.append(b, static_cast<size_t>(n));
  }
}

struct Reg { const char* name; int bits, offset; const char *kind, *set, *more; };
std::vector<Reg> table() {
  static std::vector<std::string> names, mores;
  static std::vector<Reg> all;
  if (!all.empty()) return all;
  names.reserve(128), mores.reserve(128);
  int at = 0;
  auto add = [&](std::string name, int bits, const char* kind, const char* set, std::string more) {
    names.push_back(name), mores.push_back(more);
    all.push_back({names.back().c_str(), bits, at, kind, set, mores.back().c_str()});
    at += bits / 8;
  };
  const char* general = "General Purpose Registers";
  for (int i = 0; i < 29; ++i)
    add("x" + std::to_string(i), 64, "encoding:uint;format:hex;", general,
        print("ehframe:%d;dwarf:%d;", i, i) + (i < 8 ? print("generic:arg%d;", i + 1) : ""));
  add("fp", 64, "encoding:uint;format:hex;", general, "alt-name:x29;ehframe:29;dwarf:29;generic:fp;");
  add("lr", 64, "encoding:uint;format:hex;", general, "alt-name:x30;ehframe:30;dwarf:30;generic:ra;");
  add("sp", 64, "encoding:uint;format:hex;", general, "ehframe:31;dwarf:31;generic:sp;");
  add("pc", 64, "encoding:uint;format:hex;", general, "ehframe:32;dwarf:32;generic:pc;");
  add("cpsr", 32, "encoding:uint;format:hex;", general, "ehframe:33;dwarf:33;generic:flags;");
  for (int i = 0; i < 32; ++i)
    add("v" + std::to_string(i), 128, "encoding:vector;format:vector-uint8;", "Floating Point Registers",
        print("alt-name:q%d;ehframe:%d;dwarf:%d;", i, 64 + i, 64 + i));
  add("fpsr", 32, "encoding:uint;format:hex;", "Floating Point Registers", "");
  add("fpcr", 32, "encoding:uint;format:hex;", "Floating Point Registers", "");
  return all;
}

// All of a thread's registers in the table's order.
struct All { Regs r; Vectors v; };
void* where(All& a, size_t n) {
  if (n < 31) return &a.r.x[n];
  if (n == 31) return &a.r.sp;
  if (n == 32) return &a.r.pc;
  if (n == 33) return &a.r.pstate;
  if (n < 66) return &a.v.v[n - 34];
  return n == 66 ? &a.v.fpsr : &a.v.fpcr;
}

std::string stop_packet(const Thread& t) {
  std::string s = print("T%02xthread:%x;", t.signal, t.tid);
  std::string list, pcs;
  for (auto& [tid, o] : g_threads) {
    if (!o.host || !o.stopped) continue;
    Regs r{};
    registers(o, &r);
    list += print(list.empty() ? "%x" : ",%x", tid);
    pcs += print(pcs.empty() ? "%llx" : ",%llx", (unsigned long long)r.pc);
  }
  char name[64] = {};
  peek(t.host + offsetof(ThreadHost, name), name, sizeof name - 1);
  if (name[0]) s += "hexname:" + hex(std::string(name)) + ";";
  s += "threads:" + list + ";thread-pcs:" + pcs + ";";
  All a{};
  registers(t, &a.r);
  for (size_t n : {29, 30, 31, 32, 0, 1, 2, 3, 4, 5, 6, 7, 8, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28})
    s += print("%02zx:", n) + hex(where(a, n), 8) + ";";
  if (t.reason.rfind("metype:", 0) == 0) s += t.reason + ";";
  else if (!t.reason.empty()) s += "reason:" + t.reason + ";";
  return s;
}

std::string escaped(const std::string& s) {
  std::string r;
  for (char c : s) {
    if (c == '"' || c == '\\') r += '\\';
    r += c;
  }
  return r;
}

// One image as lldb's DynamicLoaderMacOS wants it.
std::string image_json(uint64_t at, const std::string& path, uint64_t date) {
  uint32_t h[8];
  if (peek(at, h, 32) != 32 || h[0] != 0xFEEDFACF || h[5] > 1 << 20) return "";
  std::vector<uint8_t> commands(h[5]);
  if (peek(at + 32, commands.data(), h[5]) != h[5]) return "";
  std::string segments, uuid, system, sdk, minimum;
  for (size_t o = 0, i = 0; i < h[4] && o + 8 <= commands.size(); ++i) {
    uint32_t c[2];
    memcpy(c, &commands[o], 8);
    if (c[1] < 8 || o + c[1] > commands.size()) break;
    const uint8_t* p = &commands[o];
    if (c[0] == 0x19 && c[1] >= 72) {
      char name[17] = {};
      uint64_t v[4];
      uint32_t prot;
      memcpy(name, p + 8, 16);
      memcpy(v, p + 24, 32);
      memcpy(&prot, p + 56, 4);
      segments += print("%s{\"name\":\"%s\",\"vmaddr\":%llu,\"vmsize\":%llu,\"fileoff\":%llu,\"filesize\":%llu,\"maxprot\":%u}",
                        segments.empty() ? "" : ",", name, (unsigned long long)v[0], (unsigned long long)v[1],
                        (unsigned long long)v[2], (unsigned long long)v[3], prot);
    } else if (c[0] == 0x1B && c[1] >= 24) {
      for (int b = 0; b < 16; ++b) {
        uuid += print("%02X", p[8 + b]);
        if (b == 3 || b == 5 || b == 7 || b == 9) uuid += '-';
      }
    } else if (c[0] == 0x32 && c[1] >= 24) {
      uint32_t v[3];
      memcpy(v, p + 8, 12);
      const char* names[] = {"", "macosx", "iphoneos", "tvos", "watchos", "bridgeos", "maccatalyst", "iossimulator",
                             "tvossimulator", "watchossimulator", "driverkit", "xros"};
      if (v[0] < 12) system = names[v[0]];
      minimum = print("%u.%u.%u", v[1] >> 16, v[1] >> 8 & 255, v[1] & 255);
      sdk = print("%u.%u.%u", v[2] >> 16, v[2] >> 8 & 255, v[2] & 255);
    }
    o += c[1];
  }
  std::string s = print("{\"load_address\":%llu,\"mod_date\":%llu,\"pathname\":\"", (unsigned long long)at, (unsigned long long)date);
  s += escaped(path) + "\",\"uuid\":\"" + uuid + "\",";
  if (!system.empty()) s += "\"min_version_os_name\":\"" + system + "\",\"min_version_os_sdk\":\"" + minimum + "\",\"sdk\":\"" + sdk + "\",";
  s += print("\"mach_header\":{\"magic\":%u,\"cputype\":%u,\"cpusubtype\":%u,\"filetype\":%u,\"flags\":%u},\"segments\":[", h[0], h[1],
             h[2] & 0xFFFFFF, h[3], h[6]);
  return s + segments + "]}";
}

struct Image { uint64_t at; std::string path; uint64_t date; };
std::vector<Image> images() {
  std::vector<Image> all;
  std::set<uint64_t> seen;
  auto add = [&](uint64_t at, std::string path, uint64_t date) {
    if (at && seen.insert(at).second) all.push_back({at, path, date});
  };
  const uint64_t infos = peek<uint64_t>(g_info_at + offsetof(DebugInfo, dyld_infos));
  if (infos) {
    // struct dyld_all_image_infos (<mach-o/dyld_images.h>): the array's count and address, and dyld's own.
    const uint32_t count = peek<uint32_t>(infos + 4);
    const uint64_t array = peek<uint64_t>(infos + 8), dyld = peek<uint64_t>(infos + 32);
    if (array && count < 8192) {
      std::vector<uint64_t> entries(count * 3ul);
      peek(array, entries.data(), entries.size() * 8);
      for (uint32_t i = 0; i < count; ++i) add(entries[i * 3], peek_string(entries[i * 3 + 1]), entries[i * 3 + 2]);
    }
    add(dyld, "/usr/lib/dyld", 0);
  }
  if (all.size() < 2) {
    // Before dyld has made its list: the program and dyld itself, as they are mapped.
    char exe[4200] = {};
    peek(peek<uint64_t>(g_info_at + offsetof(DebugInfo, program)), exe, sizeof exe - 1);
    const uint64_t entry = peek<uint64_t>(g_info_at + offsetof(DebugInfo, entry));
    uint64_t under = 0;
    for (const Region& r : regions()) {
      if (r.lo < kGuestLo || r.perms[0] != 'r') continue;
      uint32_t h[4];
      if (peek(r.lo, h, 16) != 16 || h[0] != 0xFEEDFACF) continue;
      if (h[3] == 2) add(r.lo, exe, 0);
      if (h[3] == 7 && r.lo <= entry) under = r.lo;
    }
    add(under, "/usr/lib/dyld", 0);
  }
  return all;
}

// Memory for the debugger's own code (`expr`): an mmap made by a thread that stands in iOS code.
uint64_t remote_call(uint64_t number, std::vector<uint64_t> args) {
  for (auto& [tid, t] : g_threads) {
    Regs own;
    if (!t.host || !t.stopped || !get_set(tid, NT_PRSTATUS, &own, sizeof own) || !in_guest(own.pc)) continue;
    const std::string reason = t.reason;
    const int signal = t.signal, deliver = t.deliver, current = g_current;
    const uint32_t svc = 0xD4001001;  // svc #0x80
    const uint64_t at = own.pc & ~3ull;
    const bool had = g_breaks.count(at);
    if (had) clear_break(at);
    uint32_t was;
    peek(at, &was, 4);
    if (!poke(at, &svc, 4)) {
      if (had) set_break(at);
      continue;
    }
    Regs r = own;
    for (size_t i = 0; i < args.size(); ++i) r.x[i] = args[i];
    r.x[16] = number;
    t.deliver = 0;
    put_set(tid, NT_PRSTATUS, &r, sizeof r);
    const bool ok = run_to(tid, at + 4);
    if (ok) get_set(tid, NT_PRSTATUS, &r, sizeof r);
    poke(at, &was, 4);
    if (had) set_break(at);
    auto it = g_threads.find(tid);
    if (it == g_threads.end()) return 0;
    put_set(tid, NT_PRSTATUS, &own, sizeof own);
    it->second.reason = reason, it->second.signal = signal, it->second.deliver = deliver;
    g_current = current;
    return ok && !(r.pstate & 0x20000000) ? r.x[0] : 0;  // (the carry flag: it failed)
  }
  return 0;
}
std::map<uint64_t, uint64_t> g_allocated;

const char* os_name() {
  static std::string name;
  if (name.empty()) {
    char b[16] = {};
    peek(g_info_at + offsetof(DebugInfo, system), b, sizeof b - 1);
    name = b[0] ? b : "ios";
  }
  return name.c_str();
}

// The system's version ("27.2.1"), from the firmware's SystemVersion.plist. lldb chooses by it
// how it follows dyld.
std::string os_version() {
  std::string text;
  char b[4096];
  const char* root = getenv("CARRYSEED_ROOT");
  FILE* f = fopen((std::string(root ? root : "/data/root") + "/System/Library/CoreServices/SystemVersion.plist").c_str(), "re");
  if (!f) return "";
  while (size_t n = fread(b, 1, sizeof b, f)) text.append(b, n);
  fclose(f);
  size_t at = text.find("<key>ProductVersion</key>");
  if (at == std::string::npos || (at = text.find("<string>", at)) == std::string::npos) return "";
  at += 8;
  return text.substr(at, text.find('<', at) - at);
}

// Resumes as `vCont` says and waits for the next stop. False: the debugger is gone.
bool resume(const std::string& actions) {
  if (!g_exit.empty()) return true;
  int one = 0;
  bool rest = false;
  std::set<int> on;
  size_t at = 0;
  while (at < actions.size()) {
    size_t end = actions.find(';', at);
    std::string a = actions.substr(at, end == std::string::npos ? end : end - at);
    at = end == std::string::npos ? actions.size() : end + 1;
    if (a.empty()) continue;
    size_t colon = a.find(':');
    int tid = colon == std::string::npos ? 0 : static_cast<int>(strtol(a.c_str() + colon + 1, nullptr, 16));
    if (a[0] == 's' || a[0] == 'S') one = tid ? tid : g_current;
    else if (tid) on.insert(tid);
    else rest = true;
  }
  g_break_in = false;
  if (one && g_threads.count(one)) {
    step(one);
    g_current = one;
    if (!g_exit.empty()) return true;
    if (!rest && on.empty()) return true;
    if (g_threads.count(one) && g_threads[one].reason != "trace") return true;
  }
  // A thread that stands on a breakpoint first leaves it.
  std::vector<int> ids;
  for (auto& [tid, t] : g_threads)
    if (t.host && t.stopped && (rest || on.count(tid))) ids.push_back(tid);
  for (int tid : ids) {
    Regs own;
    if (g_threads.count(tid) && get_set(tid, NT_PRSTATUS, &own, sizeof own) && g_breaks.count(own.pc) && !g_threads[tid].deliver) {
      step(tid);
      if (!g_exit.empty()) return true;
      if (g_threads.count(tid) && g_threads[tid].reason != "trace") {
        g_current = tid;
        return true;
      }
    }
  }
  for (int tid : ids)
    if (g_threads.count(tid) && g_threads[tid].stopped) go(g_threads[tid]);
  while (true) {
    // (With some threads held, the rest go on.)
    if (reap(true)) break;
    pollfd p[2] = {{g_sock, POLLIN, 0}, {g_signals, POLLIN, 0}};
    poll(p, 2, 200);
    if (p[1].revents & POLLIN) {
      signalfd_siginfo s;
      while (read(g_signals, &s, sizeof s) > 0) {}
    }
    if (p[0].revents) {
      char b[4096];
      ssize_t n = recv(g_sock, b, sizeof b, 0);
      if (n <= 0) return false;
      g_in.append(b, static_cast<size_t>(n));
      if (g_in.find('\3') != std::string::npos) {
        g_in.erase(g_in.find('\3'), 1);
        stop_all();
        if (g_exit.empty()) {
          g_current = g_threads.count(g_pid) ? g_pid : g_threads.begin()->first;
          if (g_threads[g_current].reason.empty()) g_threads[g_current].reason = "signal", g_threads[g_current].signal = 17;
        }
        return true;
      }
    }
  }
  if (g_exit.empty()) stop_all();
  return true;
}

void detach() {
  std::vector<uint64_t> at;
  for (auto& [a, was] : g_breaks) at.push_back(a);
  if (g_exit.empty()) {
    stop_all();
    for (uint64_t a : at) clear_break(a);
    for (auto& [tid, t] : g_threads) {
      if (!t.stopped) {
        ptrace(PTRACE_INTERRUPT, tid, nullptr, nullptr);
        int status;
        if (waitpid(tid, &status, __WALL) == tid && WIFSTOPPED(status) && !(status >> 16)) t.deliver = WSTOPSIG(status);
      }
      ptrace(PTRACE_DETACH, tid, nullptr, t.deliver);
    }
  }
}

Thread* chosen() {
  auto it = g_threads.find(g_for_regs ? g_for_regs : g_current);
  if (it == g_threads.end() || !it->second.stopped) it = g_threads.find(g_current);
  return it == g_threads.end() ? nullptr : &it->second;
}

std::string first_stop() {
  if (!g_exit.empty()) return g_exit;
  if (!g_threads.count(g_current) || !g_threads[g_current].host) {
    g_current = 0;
    for (auto& [tid, t] : g_threads)
      if (t.host && (tid == g_pid || !g_current)) g_current = tid;
  }
  if (!g_threads.count(g_current)) return "S11";
  Thread& t = g_threads[g_current];
  if (t.reason.empty()) t.reason = "signal", t.signal = 17;
  return stop_packet(t);
}

// Answers one packet. False: the session is over.
bool answer(const std::string& p) {
  note("<- %.200s", p.c_str());
  auto starts = [&](const char* s) { return p.rfind(s, 0) == 0; };
  auto number = [&](size_t at) { return strtoull(p.c_str() + at, nullptr, 16); };
  if (p == "QStartNoAckMode") { reply("OK"); g_noack = true; return true; }
  if (starts("qSupported")) { reply("PacketSize=20000;QStartNoAckMode+;vContSupported+;native-signals+;SupportedCompressions="); return true; }
  if (p == "vCont?") { reply("vCont;c;C;s;S"); return true; }
  if (p == "qHostInfo") {
    const std::string version = os_version();
    reply(print("cputype:16777228;cpusubtype:2;ostype:%s;vendor:apple;endian:little;ptrsize:8;addressing_bits:47;default_packet_timeout:30;vm-page-size:16384;", os_name()) +
          (version.empty() ? "" : "os_version:" + version + ";"));
    return true;
  }
  if (p == "qProcessInfo") {
    reply(print("pid:%x;cputype:100000c;cpusubtype:0;ostype:%s;vendor:apple;endian:little;ptrsize:8;", g_pid, os_name()));
    return true;
  }
  if (p == "qC") { reply(print("QC%x", g_current)); return true; }
  if (p == "qAttached") { reply("1"); return true; }
  if (p == "qfThreadInfo") {
    std::string s;
    for (auto& [tid, t] : g_threads)
      if (t.host && t.stopped) s += print(s.empty() ? "m%x" : ",%x", tid);
    reply(s.empty() ? "l" : s);
    return true;
  }
  if (p == "qsThreadInfo") { reply("l"); return true; }
  if (starts("qRegisterInfo")) {
    size_t n = number(13);
    auto all = table();
    if (n >= all.size()) { reply("E45"); return true; }
    const Reg& r = all[n];
    reply(print("name:%s;bitsize:%d;offset:%d;", r.name, r.bits, r.offset) + r.kind + "set:" + r.set + ";" + r.more);
    return true;
  }
  if (starts("qThreadStopInfo")) {
    auto it = g_threads.find(static_cast<int>(number(15)));
    reply(it == g_threads.end() || !it->second.stopped ? "E01" : stop_packet(it->second));
    return true;
  }
  if (p == "?") { reply(first_stop()); return true; }
  if (starts("H")) {
    if (p[1] == 'g') g_for_regs = p[2] == '-' ? 0 : static_cast<int>(number(2));
    reply("OK");
    return true;
  }
  if (p[0] == 'T' && p.size() > 1) { reply(g_threads.count(static_cast<int>(number(1))) ? "OK" : "E01"); return true; }
  if (p[0] == 'p' || p[0] == 'P' || p[0] == 'g' || p[0] == 'G') {
    // (";thread:TID;" at the end where the debugger names the thread there.)
    size_t named = p.find(";thread:");
    if (named != std::string::npos) g_for_regs = static_cast<int>(number(named + 8));
    Thread* t = chosen();
    All a{};
    if (!t || !registers(*t, &a.r) || !vectors(*t, &a.v)) { reply("E01"); return true; }
    auto all = table();
    if (p[0] == 'g') {
      std::string s;
      for (size_t n = 0; n < all.size(); ++n) s += hex(where(a, n), static_cast<size_t>(all[n].bits / 8));
      reply(s);
    } else if (p[0] == 'p') {
      size_t n = number(1);
      reply(n < all.size() ? hex(where(a, n), static_cast<size_t>(all[n].bits / 8)) : "E02");
    } else {
      size_t first = 0, last = all.size(), from = 1;
      if (p[0] == 'P') {
        first = number(1), last = first + 1, from = p.find('=') + 1;
        if (first >= all.size() || from == 0) { reply("E02"); return true; }
      }
      std::string data = unhex(p.substr(from, named == std::string::npos ? named : named - from));
      size_t at = 0;
      for (size_t n = first; n < last; ++n) {
        size_t size = static_cast<size_t>(all[n].bits / 8);
        if (at + size > data.size()) break;
        memcpy(where(a, n), &data[at], size);
        at += size;
      }
      reply(set_registers(*t, a.r) && set_vectors(*t, a.v) ? "OK" : "E03");
    }
    return true;
  }
  if (starts("QSaveRegisterState")) {  // (lldb saves them one by one where this is not there)
    reply("");
    return true;
  }
  if (p[0] == 'm' || p[0] == 'x') {
    uint64_t at = number(1);
    size_t comma = p.find(','), n = comma == std::string::npos ? 0 : number(comma + 1);
    if (n > 0x20000) n = 0x20000;
    if (p[0] == 'x' && !n) { reply("OK"); return true; }  // (asked whether it is there)
    std::vector<uint8_t> b(n);
    size_t got = at >= kGuestLo ? read_plain(at, b.data(), n) : 0;
    if (!got && n) reply("E08");
    else if (p[0] == 'm') reply(hex(b.data(), got));
    else reply(std::string(reinterpret_cast<char*>(b.data()), got), true);
    return true;
  }
  if (p[0] == 'M' || p[0] == 'X') {
    uint64_t at = number(1);
    size_t colon = p.find(':');
    if (colon == std::string::npos || at < kGuestLo) { reply("E09"); return true; }
    std::string data = p[0] == 'M' ? unhex(p.substr(colon + 1)) : p.substr(colon + 1);
    std::vector<uint64_t> lifted;
    for (auto it = g_breaks.lower_bound(at >= 3 ? at - 3 : 0); it != g_breaks.end() && it->first < at + data.size(); ++it) lifted.push_back(it->first);
    for (uint64_t b : lifted) clear_break(b);
    bool ok = data.empty() || poke(at, data.data(), data.size());
    for (uint64_t b : lifted) set_break(b);
    reply(ok ? "OK" : "E09");
    return true;
  }
  if (starts("Z0,") || starts("z0,")) {
    uint64_t at = number(3);
    if (p[0] == 'z') clear_break(at), reply("OK");
    else reply(at >= kGuestLo && set_break(at) ? "OK" : "E09");
    return true;
  }
  if (starts("_M")) {
    size_t comma = p.find(',');
    uint64_t size = (number(2) + 0x3FFF) & ~0x3FFFull;
    std::string perms = comma == std::string::npos ? "rw" : p.substr(comma + 1);
    uint64_t prot = (perms.find('r') != std::string::npos ? 1 : 0) | (perms.find('w') != std::string::npos ? 2 : 0) |
                    (perms.find('x') != std::string::npos ? 4 : 0);
    uint64_t at = remote_call(197, {0, size, prot, 0x1002, ~0ull, 0});  // mmap: private, anonymous
    if (at) g_allocated[at] = size;
    reply(at ? print("%llx", (unsigned long long)at) : "E10");
    return true;
  }
  if (starts("_m")) {
    uint64_t at = number(2);
    auto it = g_allocated.find(at);
    if (it != g_allocated.end()) {
      remote_call(73, {at, it->second});  // munmap
      g_allocated.erase(it);
    }
    reply("OK");
    return true;
  }
  if (starts("qMemoryRegionInfo:")) {
    uint64_t at = number(18), before = 0;
    for (const Region& r : regions()) {
      if (at < r.lo) {
        reply(print("start:%llx;size:%llx;", (unsigned long long)std::max(before, uint64_t{0}), (unsigned long long)(r.lo - before)));
        return true;
      }
      if (at < r.hi) {
        std::string perms;
        for (char c : r.perms) if (c == 'r' || c == 'w' || c == 'x') perms += c;
        reply(print("start:%llx;size:%llx;permissions:%s;", (unsigned long long)r.lo, (unsigned long long)(r.hi - r.lo), perms.c_str()));
        return true;
      }
      before = r.hi;
    }
    reply(print("start:%llx;size:%llx;", (unsigned long long)before, (unsigned long long)(~0ull - before)));
    return true;
  }
  if (p == "qMemoryRegionInfo") { reply("OK"); return true; }
  if (p == "qShlibInfoAddr") {
    uint64_t at = peek<uint64_t>(g_info_at + offsetof(DebugInfo, dyld_infos));
    reply(at ? print("%llx", (unsigned long long)at) : "E45");
    return true;
  }
  if (p == "jGetLoadedDynamicLibrariesInfos:") { reply("OK"); return true; }  // (asked whether it is there)
  if (starts("jGetLoadedDynamicLibrariesInfos:")) {
    std::set<uint64_t> only;
    size_t list = p.find("\"solib_addresses\":[");
    if (list != std::string::npos) {
      const char* s = p.c_str() + list + 19;
      while (*s && *s != ']') {
        char* end;
        only.insert(strtoull(s, &end, 0));
        if (end == s) break;
        s = *end == ',' ? end + 1 : end;
      }
    }
    std::string s;
    for (const Image& i : images()) {
      if (list != std::string::npos && !only.count(i.at)) continue;
      std::string one = image_json(i.at, i.path, i.date);
      if (!one.empty()) s += (s.empty() ? "" : ",") + one;
    }
    reply("{\"images\":[" + s + "]}", true);
    return true;
  }
  if (starts("vCont;") || p == "c" || p == "s" || (p[0] == 'C' && p.size() >= 3)) {
    if (!resume(starts("vCont;") ? p.substr(6) : p[0] == 's' ? "s" : "c")) return false;
    reply(first_stop());
    return g_exit.empty();
  }
  if (p == "k") {
    kill(g_pid, SIGKILL);
    reply("X09");
    g_exit = "X09";
    return false;
  }
  if (p[0] == 'D') {
    reply("OK");
    return false;
  }
  if (starts("QThreadSuffixSupported") || starts("QListThreadsInStopReply") || starts("QSetDetachOnError") ||
      starts("QEnableErrorStrings")) { reply("OK"); return true; }
  reply("");
  return true;
}

[[noreturn]] void fail(const char* f, const char* more = "") {
  printf("error: ");
  printf(f, more);
  printf("\n");
  exit(1);
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 3) fail("carryseed-gdb PID PORT [wait]%s");
  g_pid = atoi(argv[1]);
  g_debug = getenv("GDBSERVE_DEBUG") != nullptr;
  const bool from_start = argc > 3 && !strcmp(argv[3], "wait");
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/mem", g_pid);
  g_mem = open(path, O_RDWR | O_CLOEXEC);
  if (g_mem < 0) fail("no such process (%s)", strerror(errno));

  // ikernel's DebugInfo, by its magic, in the program's own data.
  for (const Region& r : regions()) {
    if (r.name.find("ikernel") == std::string::npos && r.lo >= kGuestLo && g_image_hi && r.lo > g_image_hi + (16 << 20)) break;
    if (r.name.find("/ikernel") != std::string::npos) {
      if (!g_image_lo) g_image_lo = r.lo;
      g_image_hi = r.hi;
    }
    const bool data = r.perms[1] == 'w' && (r.name.find("/ikernel") != std::string::npos || (g_image_hi && r.lo == g_image_hi && r.name.empty()));
    if (!data) continue;
    std::vector<uint64_t> words((r.hi - r.lo) / 8);
    size_t n = peek(r.lo, words.data(), words.size() * 8) / 8;
    for (size_t i = 0; i + 1 < n && !g_info_at; ++i)
      if (words[i] == DebugInfo::kMagic1 && words[i + 1] == DebugInfo::kMagic2) g_info_at = r.lo + i * 8;
  }
  if (!g_info_at) fail("this is not one of iOS's processes%s");

  sigset_t set;
  sigemptyset(&set);
  sigaddset(&set, SIGCHLD);
  sigprocmask(SIG_BLOCK, &set, nullptr);
  g_signals = signalfd(-1, &set, SFD_NONBLOCK | SFD_CLOEXEC);
  signal(SIGPIPE, SIG_IGN);

  int listener = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), on = 1;
  setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
  sockaddr_in a{};
  a.sin_family = AF_INET;
  a.sin_port = htons(static_cast<uint16_t>(atoi(argv[2])));
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(listener, reinterpret_cast<sockaddr*>(&a), sizeof a) || listen(listener, 1)) fail("the port: %s", strerror(errno));

  // Every thread; a thread made meanwhile is found in the next round.
  snprintf(path, sizeof path, "/proc/%d/task", g_pid);
  for (bool more = true; more;) {
    more = false;
    DIR* d = opendir(path);
    if (!d) fail("the process ended%s");
    while (dirent* e = readdir(d)) {
      int tid = atoi(e->d_name);
      if (tid <= 0 || g_threads.count(tid)) continue;
      if (ptrace(PTRACE_SEIZE, tid, nullptr, PTRACE_O_TRACECLONE) != 0) {
        if (tid == g_pid) fail(errno == EPERM ? "a debugger is attached to it already%s" : "cannot attach (%s)", errno == EPERM ? "" : strerror(errno));
        continue;
      }
      Thread t;
      t.tid = tid;
      g_threads.emplace(tid, t);
      more = true;
    }
    closedir(d);
  }
  if (from_start) {
    // Held before its first instruction (POSIX_SPAWN_START_SUSPENDED): stop it there, and let
    // it go.
    uint64_t entry = 0;
    for (int i = 0; i < 5000 && !entry; ++i) {
      entry = peek<uint64_t>(g_info_at + offsetof(DebugInfo, entry));
      if (!entry) usleep(1000);
    }
    uint64_t hold = 0;
    for (int i = 0; i < 100 && entry && !hold; ++i) {
      hold = peek<uint64_t>(g_info_at + offsetof(DebugInfo, hold));
      if (!hold) usleep(1000);
    }
    const int32_t none = 0;
    if (!hold || !set_break(entry) || !poke(hold, &none, sizeof none)) fail("it was not held at its start%s");
    for (int i = 0; i < 20000 && g_exit.empty(); ++i) {
      if (reap(true)) break;
      usleep(1000);
    }
    clear_break(entry);
  }
  stop_all();
  if (g_threads.count(g_current) && g_threads[g_current].reason == "breakpoint") g_threads[g_current].reason = "signal", g_threads[g_current].signal = 17;
  if (!g_exit.empty()) fail("the process ended%s");
  socklen_t an = sizeof a;
  getsockname(listener, reinterpret_cast<sockaddr*>(&a), &an);
  printf("listening %d\n", ntohs(a.sin_port));
  fflush(stdout);

  if (readable(listener, 60000) && (g_sock = accept4(listener, nullptr, nullptr, SOCK_CLOEXEC)) >= 0) {
    close(listener);
    setsockopt(g_sock, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
    std::string got;
    while (packet(&got) && answer(got)) {}
  }
  detach();
  return 0;
}
