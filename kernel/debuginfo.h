// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once
#include <atomic>
#include <cstdint>
#include <signal.h>
#include <ucontext.h>

namespace idroid {

// What a debugger outside (tools/gdbserve) reads of a guest process: one of these is in the
// data of every ikernel, found there by its magic.
struct DebugInfo {
  static constexpr uint64_t kMagic1 = 0x495244454544454Bull, kMagic2 = 0x5F474442494E464Full;
  static constexpr int kMaxThreads = 1024;
  // The instruction a process under a debugger runs in ikernel to say that the program faulted.
  static constexpr uint32_t kDebugBrk = 0xD420FB00;  // brk #0x7d8
  uint64_t magic1, magic2;
  uint64_t threads;     // the live threads' ThreadHosts (kMaxThreads pointers, null: none)
  uint64_t guest_hi;    // guest addresses are below this
  uint64_t dyld_infos;  // dyld's dyld_all_image_infos, 0 until dyld said where
  uint64_t entry;       // dyld's first instruction, once the program is loaded
  uint64_t program;     // the program's path, as the guest names it
  uint64_t hold;        // while it is held before its first instruction (POSIX_SPAWN_START_SUSPENDED):
                        // the count that holds it; 0 written there lets it go
  int32_t pid;          // the guest's process id
  char system[16];      // "ios", "watchos", "tvos", "xros"
};
extern DebugInfo g_debug_info;

// Whether a debugger is attached to a process (a host's process id; 0: this one).
bool debugged(int32_t host_pid = 0);
// Tells the debugger, if there is one, that the program faulted, or is about to end by a signal
// of its own (type 0): Darwin's signal, the Mach exception and its codes. The program's
// registers are in uc, and the debugger may change them. Returns once the debugger lets it go
// on; false where there is none.
bool debugger_told(ucontext_t* uc, int dsig, int type, int64_t code, int64_t subcode);

}  // namespace idroid
