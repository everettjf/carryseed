<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Measuring performance

A change made for speed comes with numbers taken the same way before and after it.
`scripts/perf.py` takes them from a running device:

```sh
scripts/build-guest.sh                      # builds tests/perf/rtbench for iOS and for this Mac
scripts/perf.py device="Test 14"            # idle CPU and rtbench on a running device
scripts/perf.py device="Test 14" --start    # stops it first and times its start as well
```

It talks to the running app through the `carryseed` command, the same way an agent does.
The benchmark is pushed into the device and run there, so the device needs **Develop on this device** on (Settings > General).
Point `CARRYSEED_CONTROL_SOCKET` at a second app to measure a test copy without touching your own devices.

What it reports:

- **`start_s`**: seconds from `carryseed start` until the device is Running (the VM is up; iOS is still booting).
- **`idle_cpu_percent`**: CPU used by the device's own processes, in percent of one core. `krun-vm` is the VM itself, guest Linux and iOS included. It is measured on the Home Screen with nothing happening, after `--settle` seconds (default 20), over `--idle` seconds (default 30).
- **`rtbench_ms`**: `tests/perf/rtbench` inside the device (`ikernel`) and on this Mac (`xnu`), in milliseconds. Each loop runs three times and its fastest run counts.
- **`rtbench_failed_calls`**: loops in which some calls failed; their times mean little.

`rtbench` times the kernel calls iOS programs make most:

- `getppid`, `stat` (a file, a deep path, a missing path), `open`/`close` and `getxattr`
- `vm_region` walking the address space
- Mach port allocation, a message to the program's own port, and an `EVFILT_USER` kevent
- thread creation and `dispatch_apply`

The XNU column shows how far each call has to go. It is not a target to match exactly: XNU checks permissions and sandboxing that ikernel does not, and ikernel answers some Mach calls inside the process.

## Baseline: 0.10.24

Measured on 2026-12-20: an iPhone 14 device on an Apple M6 Mac (2 performance and 4 efficiency cores, 32 GB) running macOS 27.3.
The device had 8 vCPUs and 10 GB of memory.

| Measure | 0.10.24 |
| --- | ---: |
| Start until Running | 4.4 s |
| Idle CPU, `krun-vm` | 104 % |
| Idle CPU, `gpu-host` | 0.5 % |
| Idle CPU, `gvproxy` | 0.0 % |

| `rtbench` (ms) | ikernel | XNU |
| --- | ---: | ---: |
| `getppid_100k` | 1.44 | 9.47 |
| `stat_10k` | 25.45 | 8.18 |
| `stat_deep_10k` | 34.85 | 8.55 |
| `stat_missing_10k` | 20.65 | 5.90 |
| `open_close_10k` | 18.96 | 63.27 |
| `getxattr_10k` | 16.92 | 51.32 |
| `vm_region_5k` | 90.77 | 2.05 |
| `port_alloc_10k` | 0.95 | 2.37 |
| `mach_msg_self_10k` | 0.56 | 2.41 |
| `kevent_user_30k` | 5.97 | 5.72 |
| `thread_create_join_200` | 8.30 | 2.70 |
| `dispatch_apply_100x1k` | 0.22 | 0.15 |

What the baseline shows:

- **A device that is doing nothing still keeps about one Mac core busy** (`krun-vm`). Taken up in 0.10.26.
- **`vm_region` is about 44 times slower than XNU's**, and `stat` three to four times. Both are path and address-space lookups. Taken up in 0.10.27.

## 0.10.26: an idle device no longer keeps a core busy

The core was configd's. It watches a kqueue of file notifications from its main queue: libdispatch watches the kqueue's descriptor for EVFILT_READ, as it does for any descriptor.
In ikernel that descriptor is an eventfd that grows each time one of the kqueue's knotes fires, and nothing ever emptied it.
After the first notification it was readable for good, so configd collected nothing and was woken again, about 5,200 times a second.
Its two threads and ikernel's waker took half a core in the guest, and the wake-ups (about 160,000 interrupts and 310,000 context switches a second in the VM) cost the rest.
Now the eventfd is emptied once the kqueue has nothing left to give, as XNU's kqueue stops being readable; `tests/abi/kqreadable` records XNU's answer.

Same Mac and device as above:

| Measure | 0.10.24 | 0.10.26 |
| --- | ---: | ---: |
| Idle CPU, `krun-vm` | 104 % | 19.6 % |
| Interrupts in the VM, a second | about 158,000 | about 1,850 |
| Context switches in the VM, a second | about 314,000 | about 2,360 |

What remains is mostly backboardd's compositor, which draws the still Home Screen about 10 times a second.
On 0.10.26, an iPhone Duo device idles at 31 % (`krun-vm`) and 7 % (`gpu-host`), and an Apple Vision Pro device at 60 % and 20 %.

## 0.10.27: `vm_region` asks the Linux kernel for one mapping

`vm_region` (and `mach_vm_region` on another task) found its answer by reading the whole of `/proc/self/maps` and taking the first mapping that ended above the address: in a process of a few thousand mappings, some 18 µs a call.
It now asks the Linux kernel for that one mapping with `PROCMAP_QUERY`, an ioctl on the same file since Linux 6.11 (the VM runs 6.12), and reads the text only where the kernel cannot answer.
`tests/host/regiontest` checks the two answers agree on a live process, PROT_NONE mappings and shared ones among them.

| Benchmark | 0.10.24 | 0.10.27 | XNU |
| --- | ---: | ---: | ---: |
| vm_region_5k | 90.77 | 3.91 | 1.91 |

`stat` is still three to four times XNU's: ikernel walks the path a component at a time (`lstat` on each, to turn the guest's symbolic links into host paths), and most of the rest is the trap itself.
Making it faster means remembering what each component is between calls, and forgetting it when any process renames or links over it; that is left for later.

## 0.10.51: calls answered without a trap, and large messages in one go

From Ryan Nair's pull requests #26, #27 and #28, measured on an M6 with an iPhone 14 device, 0.10.50 before and 0.10.51 after:

| | 0.10.50 | 0.10.51 |
|---|---|---|
| `getppid_100k` (ms) | 1.52 | 0.32 |
| a 1 MiB message and its answer over a Unix socket (µs) | 401 | 52 |
| `krun-vm`, idle (% of a core) | 24.7 | 21.7 |

- `getpid`, `getppid`, the uid and gid calls, `thread_selfid`, `kdebug_trace*`, `task_self_trap` and `host_self_trap` are answered in the svc trampoline (`kernel/entry.S`), with no register frame saved.
- A Mac's Unix socket lets its writer only 8 KiB ahead of the reader. Both ends of the VM's sockets now ask for 256 KiB (`spikes/mac-gpu/unix-sndbuf.c` measures it).
- kevent's timer thread sleeps while no timer is due. The idle figures are one run each, too few to call the difference a saving.
