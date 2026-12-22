// SPDX-License-Identifier: GPL-3.0-or-later

// The end of a file in a shared mapping. A guest page is 16 KiB and reads as zeros past the end
// of the file it holds; the Linux pages here are 4 KiB, and those of that guest page wholly past
// the end raise SIGBUS. One that is touched gets a page of zeros, and is the file's again once the
// file has grown over it: what is written to a file shows in its shared mappings.
#pragma once
#include <cstdint>

namespace idroid::mapeof {

// A SIGBUS at `addr`: true when it was such a page and has its zeros now. For signal handlers.
bool on_fault(uint64_t addr);
// Files may have grown (a write, or a look at a file's size, which another process may have
// changed): the pages of zeros the files reach now are the files' again.
void file_changed();
void reset_after_fork();

}  // namespace idroid::mapeof
