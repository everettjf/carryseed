// SPDX-License-Identifier: GPL-3.0-or-later

// The Wi-Fi of iOS's en0: a radio that is on, on one network whose name is Carryseed, which is how the
// Mac's own network looks from inside. iOS turns it off and on in Settings and Control Center, and
// is offline meanwhile. What wifid, configd and SpringBoard see of it is the same shared state.
// From iDroid (kernel/wifi.h; GPL-3.0-or-later), which shows an Android phone's Wi-Fi.
#pragma once
#include <cstddef>
#include <cstdint>

#include "trap.h"

namespace idroid::wifi {

// en0's address: the one the device tree gives this device (iokit::init), so that configd, MobileGestalt
// and the interface itself say the same.
inline uint8_t g_en0_mac[6] = {0x02, 0xd2, 0x7a, 0x00, 0x00, 0x01};

// Allocates the shared state (--wifi); call once, before the first fork and iokit::init().
void init();
bool enabled();

bool powered();
bool associated();
// Wi-Fi is there and off, or not on its network: nothing but this device can be reached.
inline bool offline() { return enabled() && !associated(); }

// Fork hooks for per-process kernel-event socket state.
void before_fork();
void after_fork(bool child);

// Opens a PF_SYSTEM / SYSPROTO_EVENT socketpair delivering Apple80211 + network events.
int open_kev_socket();
bool set_kev_filter(int fd, uint64_t arg, trap::Sys* out);
void on_fd_closed(int fd);

// Handles Apple80211 ioctls (SIOCGA80211 / SIOCSA80211) and interface write acks.
// Returns true if handled.
bool handle_ioctl(int fd, uint32_t cmd, uint64_t arg, trap::Sys* out);

}  // namespace idroid::wifi
