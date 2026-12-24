// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once

#include <cstddef>
#include <cstdint>

namespace idroid::trap {

// Whether the guest could read (or write) the n bytes at addr, as its own access would: a page
// that is made ready on its first touch is made ready. Nothing is changed by asking.
bool can_read(uint64_t addr, size_t n);
bool can_write(uint64_t addr, size_t n);

// False where a pointer argument of the BSD call is to no memory the call could use, which is
// EFAULT for the caller (args.cpp).
bool args_ok(int num, const uint64_t* a);

}  // namespace idroid::trap
