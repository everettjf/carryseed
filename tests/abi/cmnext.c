// SPDX-License-Identifier: GPL-3.0-or-later

// getattrlist's extended common attributes (FSOPT_ATTR_CMN_EXTENDED: the fork group's bits), which
// FSEventStreamCreate asks for the path of the folder it is to watch.
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/stat.h>

#include "abi.h"

static unsigned char g_buf[2048];

static int ask(const char* path, unsigned common, unsigned ext, unsigned long options) {
  struct attrlist al = {0};
  al.bitmapcount = ATTR_BIT_MAP_COUNT;
  al.commonattr = common, al.forkattr = ext;
  memset(g_buf, 0xAA, sizeof g_buf);
  return getattrlist(path, &al, g_buf, sizeof g_buf, options) ? errno : 0;
}

static void one(const char* what, const char* path) {
  char key[64], real[1024];
  struct stat st;
  stat(path, &st);
  realpath(path, real);
  const unsigned all = ATTR_CMNEXT_LINKID | ATTR_CMNEXT_NOFIRMLINKPATH | ATTR_CMNEXT_REALDEVID | ATTR_CMNEXT_REALFSID;
  int e = ask(path, ATTR_CMN_RETURNED_ATTRS, all, FSOPT_ATTR_CMN_EXTENDED);
  unsigned len, set[5], dev, fsid[2];
  unsigned long long link;
  attrreference_t ref;
  memcpy(&len, g_buf, 4), memcpy(set, g_buf + 4, 20), memcpy(&link, g_buf + 24, 8), memcpy(&ref, g_buf + 32, 8);
  memcpy(&dev, g_buf + 40, 4), memcpy(fsid, g_buf + 44, 8);
  snprintf(key, sizeof key, "%s", what);
  REC(key, "errno %d, returned %#x %#x %#x %#x %#x", e, set[0], set[1], set[2], set[3], set[4]);
  // (A Mac's path begins with the volume's: /System/Volumes/Data.)
  const char* name = (char*)g_buf + 32 + ref.attr_dataoffset;
  const size_t n = strlen(name), r = strlen(real);
  snprintf(key, sizeof key, "%s, path", what);
  REC(key, "at %d, its length counts the end: %d, the file's: %d", ref.attr_dataoffset, ref.attr_length == n + 1,
      n >= r && !strcmp(name + n - r, real));
  snprintf(key, sizeof key, "%s, ids", what);
  REC(key, "file %d, device %d, volume %d", link == st.st_ino, dev == (unsigned)st.st_dev, fsid[0] == (unsigned)st.st_dev);
  snprintf(key, sizeof key, "%s, whole length", what);
  REC(key, "%d", len == ((52 + n + 1 + 3) & ~3u));
}

int main(void) {
  char dir[] = "/private/var/tmp/cmnext.XXXXXX", file[64];
  mkdtemp(dir);
  snprintf(file, sizeof file, "%s/file", dir);
  close(open(file, O_CREAT | O_WRONLY, 0644));
  one("folder", dir);
  one("file", file);
  REC("without the option", "errno %d", ask(dir, ATTR_CMN_RETURNED_ATTRS, ATTR_CMNEXT_NOFIRMLINKPATH, 0));
  unlink(file);
  rmdir(dir);
  ABI_END();
  return 0;
}
