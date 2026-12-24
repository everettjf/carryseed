// SPDX-License-Identifier: GPL-3.0-or-later

// Threads that ask for the same address at once, as malloc does to grow a block in place: one gets
// it, the others are refused (vm_allocate, mach_vm_map) or given another place (mmap's hint).
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/mman.h>

#include "abi.h"

// (The iOS SDK leaves <mach/mach_vm.h> out.)
kern_return_t mach_vm_allocate(vm_map_t, mach_vm_address_t*, mach_vm_size_t, int);
kern_return_t mach_vm_deallocate(vm_map_t, mach_vm_address_t, mach_vm_size_t);
kern_return_t mach_vm_map(vm_map_t, mach_vm_address_t*, mach_vm_size_t, mach_vm_offset_t, int, mem_entry_name_port_t,
                          memory_object_offset_t, boolean_t, vm_prot_t, vm_prot_t, vm_inherit_t);

enum { kThreads = 8, kSlots = 4, kRounds = 20000 };
static mach_vm_address_t base;
static atomic_int ready, go;
static atomic_int holders[kSlots];
static atomic_int shared[3], got[3], failed;

static void* ask(void* arg) {
  unsigned seed = (unsigned)(uintptr_t)arg * 2654435761u + 1;
  ready++;
  while (!go) {}
  for (int i = 0; i < kRounds; ++i) {
    seed = seed * 1103515245u + 12345u;
    const unsigned slot = (seed >> 16) % kSlots, way = (seed >> 20) % 3;
    mach_vm_address_t at = base + slot * vm_page_size;
    if (way == 0) {
      if (mach_vm_allocate(mach_task_self(), &at, vm_page_size, VM_FLAGS_FIXED)) continue;
    } else if (way == 1) {
      if (mach_vm_map(mach_task_self(), &at, vm_page_size, 0, VM_FLAGS_FIXED, MEMORY_OBJECT_NULL, 0, FALSE,
                      VM_PROT_DEFAULT, VM_PROT_ALL, VM_INHERIT_DEFAULT))
        continue;
    } else {
      void* p = mmap((void*)at, vm_page_size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
      if (p == MAP_FAILED) { failed++; continue; }
      at = (mach_vm_address_t)p;
    }
    if (at < base || at >= base + kSlots * vm_page_size) {
      mach_vm_deallocate(mach_task_self(), at, vm_page_size);
      continue;
    }
    atomic_int* h = &holders[(at - base) / vm_page_size];
    got[way]++;
    if (atomic_fetch_add(h, 1) != 0) shared[way]++;
    *(volatile unsigned*)at = seed;
    for (volatile int spin = 0; spin < 3000; ++spin) {}
    if (*(volatile unsigned*)at != seed) shared[way]++;
    atomic_fetch_sub(h, 1);
    mach_vm_deallocate(mach_task_self(), at, vm_page_size);
  }
  return NULL;
}

int main(void) {
  pthread_t t[kThreads];
  for (int i = 0; i < kThreads; ++i) pthread_create(&t[i], NULL, ask, (void*)(uintptr_t)(i + 1));
  while (ready < kThreads) {}  // (their stacks are made: none takes the range)
  mach_vm_allocate(mach_task_self(), &base, kSlots * vm_page_size, VM_FLAGS_ANYWHERE);
  mach_vm_deallocate(mach_task_self(), base, kSlots * vm_page_size);
  go = 1;
  for (int i = 0; i < kThreads; ++i) pthread_join(t[i], NULL);
  const char* names[] = {"vm_allocate", "mach_vm_map", "mmap"};
  for (int i = 0; i < 3; ++i)
    REC(names[i], "got it: %s, while another had it: %s", got[i] ? "yes" : "no", shared[i] ? "yes" : "no");
  REC("failed", "%d", failed);
  ABI_END();
  return 0;
}
