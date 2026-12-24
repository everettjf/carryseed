// SPDX-License-Identifier: GPL-3.0-or-later

// /dev/fsevents: what fseventsd reads of every change to the files, for the programs that watch
// folders with FSEventStreamCreate (fileproviderd for the Files app, and others).
#pragma once
#include <cstdint>

#include "trap.h"

namespace idroid::fsevents {

// Handles the ioctls of /dev/fsevents (FSEVENTS_CLONE) and of the descriptors it gives. Returns
// true if `cmd` is one.
bool handle_ioctl(int fd, uint32_t cmd, uint64_t arg, trap::Sys* out);

}  // namespace idroid::fsevents
