// SPDX-License-Identifier: GPL-3.0-or-later

// kpersona_find: what naming nothing, or what is not there, answers. Which personas there
// are is the machine's own, so nothing here finds one.
#include <errno.h>
#include <stddef.h>
#include <sys/types.h>

#include "abi.h"

extern int kpersona_find(const char* name, uid_t uid, uid_t* id, size_t* idlen);
extern int kpersona_find_by_type(int type, uid_t* id, size_t* idlen);

#define FIND(key, call)                                              \
  do {                                                               \
    uid_t ids[8] = {0};                                              \
    size_t n = 8;                                                    \
    errno = 0;                                                       \
    int r = call;                                                    \
    REC(key, "r=%d errno=%d n=%zu", r, r < 0 ? errno : 0, n);        \
  } while (0)

int main(void) {
  FIND("nothing named", kpersona_find(NULL, (uid_t)-1, ids, &n));
  FIND("a name that is not there", kpersona_find("00000000-0000-0000-0000-000000000000", (uid_t)-1, ids, &n));
  FIND("an id that is not there", kpersona_find(NULL, 987654, ids, &n));
  FIND("a type that is not there", kpersona_find_by_type(1, ids, &n));
  FIND("a type there is none of", kpersona_find_by_type(99, ids, &n));
  FIND("type 0", kpersona_find_by_type(0, ids, &n));
  FIND("no count", kpersona_find(NULL, 987654, ids, NULL));
  ABI_END();
  return 0;
}
