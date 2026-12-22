// SPDX-License-Identifier: GPL-3.0-or-later

#include "mapeof.h"

#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <new>

#include "lock.h"
#include "log.h"
#include "maps_reader.h"
#include "vm.h"

namespace idroid::mapeof {
namespace {

constexpr uint64_t kHostPage = 4096;
constexpr int kMost = 512;

Lock g_lock;                    // the table, and the pages it names being changed
uint64_t g_pages[kMost];        // guarded by g_lock: the pages that have zeros
std::atomic<int> g_count{0};

// Whether the byte at `addr` can be read, without a fault where it cannot.
bool readable(uint64_t addr) {
  char c;
  iovec to{&c, 1}, from{reinterpret_cast<void*>(addr), 1};
  return process_vm_readv(getpid(), &to, 1, &from, 1, 0) == 1;
}

struct Mapping {
  bool found = false, shared = false, file = false;
  int prot = 0;
};

Mapping mapping_at(int maps, uint64_t addr) {
  procmap_query q{};
  q.size = sizeof q;
  q.query_addr = addr;
  Mapping m;
  if (ioctl(maps, PROCMAP_QUERY, &q) != 0) return m;
  m.found = true;
  m.shared = (q.vma_flags & PROCMAP_QUERY_VMA_SHARED) != 0;
  m.file = q.inode != 0;
  m.prot = static_cast<int>(q.vma_flags & 7);
  return m;
}

uint64_t guest_page(uint64_t page) { return page & ~(vm::kPage - 1); }

// The page of zeros at `page` is the file's again if the file reaches it: true when it is done
// with (that, or the mapping has gone).
bool give_back(int maps, uint64_t page) {
  const uint64_t base = guest_page(page);
  const Mapping zeros = mapping_at(maps, page), file = mapping_at(maps, base);
  // Unmapped or mapped anew since: guest mappings are whole guest pages, so the first page tells.
  if (!zeros.found || zeros.file || zeros.shared || !file.found || !file.file || !file.shared) return true;
  // The same part of the file mapped a second time (mremap of nothing out of a shared mapping):
  // no descriptor is needed, and closing one would let go of the process's locks on the file.
  void* again = mremap(reinterpret_cast<void*>(base), 0, vm::kPage, MREMAP_MAYMOVE);
  if (again == MAP_FAILED) return true;
  const uint64_t at = reinterpret_cast<uint64_t>(again), from = at + (page - base);
  bool done = false;
  if (readable(from) || (file.prot & PROT_READ) == 0) {
    done = mremap(reinterpret_cast<void*>(from), kHostPage, kHostPage, MREMAP_MAYMOVE | MREMAP_FIXED,
                  reinterpret_cast<void*>(page)) != MAP_FAILED;
  }
  if (done) {
    if (from > at) munmap(again, from - at);
    if (from + kHostPage < at + vm::kPage)
      munmap(reinterpret_cast<void*>(from + kHostPage), at + vm::kPage - from - kHostPage);
  } else {
    munmap(again, vm::kPage);
  }
  return done;
}

// Holds g_lock.
void sweep() {
  const int maps = open("/proc/self/maps", O_RDONLY | O_CLOEXEC);
  if (maps < 0) return;
  int kept = 0;
  const int n = g_count.load(std::memory_order_relaxed);
  for (int i = 0; i < n; ++i)
    if (!give_back(maps, g_pages[i])) g_pages[kept++] = g_pages[i];
  g_count.store(kept, std::memory_order_release);
  close(maps);
}

}  // namespace

bool on_fault(uint64_t addr) {
  const uint64_t page = addr & ~(kHostPage - 1), base = guest_page(page);
  if (page == base || !vm::in_guest(addr)) return false;
  const int saved = errno;
  bool ok = false;
  {
    Hold hold(g_lock);
    if (readable(page)) {
      ok = true;  // another thread's fault was first, or the file has grown
    } else if (readable(base)) {
      const int maps = open("/proc/self/maps", O_RDONLY | O_CLOEXEC);
      const Mapping m = maps < 0 ? Mapping{} : mapping_at(maps, page);
      if (maps >= 0) close(maps);
      if (m.found && m.file && m.shared) {
        ok = mmap(reinterpret_cast<void*>(page), kHostPage, m.prot, MAP_FIXED | MAP_PRIVATE | MAP_ANONYMOUS, -1, 0) !=
             MAP_FAILED;
        if (ok) {
          int n = g_count.load(std::memory_order_relaxed);
          if (n == kMost) {
            sweep();  // those of mappings that have gone
            n = g_count.load(std::memory_order_relaxed);
          }
          if (n < kMost) {
            g_pages[n] = page;
            g_count.store(n + 1, std::memory_order_release);
          } else {
            logf("ikernel: page %#llx past a file's end stays zeros: too many of them", (unsigned long long)page);
          }
          sweep();  // the file may have grown since the fault
        }
      }
    }
  }
  errno = saved;
  return ok;
}

void file_changed() {
  if (__builtin_expect(g_count.load(std::memory_order_acquire) == 0, 1)) return;
  const int saved = errno;
  {
    Hold hold(g_lock);
    sweep();
  }
  errno = saved;
}

void reset_after_fork() { new (&g_lock) Lock(); }

}  // namespace idroid::mapeof
