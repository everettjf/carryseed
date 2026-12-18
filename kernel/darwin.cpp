// SPDX-License-Identifier: GPL-3.0-or-later

#include "darwin.h"
#include "private_fd.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <unistd.h>

#include "path.h"

namespace idroid::darwin {

int err(int e) {
  if (e >= 1 && e <= 34 && e != 11) return e;
  switch (e) {
    case EAGAIN: return EAGAIN_;
    case EDEADLK: return EDEADLK_;
    case ENAMETOOLONG: return ENAMETOOLONG_;
    case ENOLCK: return ENOLCK_;
    case ENOSYS: return ENOSYS_;
    case ENOTEMPTY: return ENOTEMPTY_;
    case ELOOP: return ELOOP_;
    case ENOMSG: return 91;
    case EIDRM: return 90;
    case ENODATA: return ENOATTR_;
    case ETIME: return 101;
    case EPROTO: return 100;
    case EBADMSG: return 94;
    case EOVERFLOW: return EOVERFLOW_;
    case EILSEQ: return 92;
    case ENOTSOCK: return ENOTSOCK_;
    case EDESTADDRREQ: return 39;
    case EMSGSIZE: return 40;
    case EPROTOTYPE: return 41;
    case ENOPROTOOPT: return ENOPROTOOPT_;
    case EPROTONOSUPPORT: return EPROTONOSUPPORT_;
    case ESOCKTNOSUPPORT: return 44;
    case EOPNOTSUPP: return ENOTSUP_;
    case EPFNOSUPPORT: return 46;
    case EAFNOSUPPORT: return EAFNOSUPPORT_;
    case EADDRINUSE: return 48;
    case EADDRNOTAVAIL: return 49;
    case ENETDOWN: return 50;
    case ENETUNREACH: return 51;
    case ENETRESET: return 52;
    case ECONNABORTED: return 53;
    case ECONNRESET: return 54;
    case ENOBUFS: return 55;
    case EISCONN: return 56;
    case ENOTCONN: return 57;
    case ESHUTDOWN: return 58;
    case ETOOMANYREFS: return 59;
    case ETIMEDOUT: return ETIMEDOUT_;
    case ECONNREFUSED: return ECONNREFUSED_;
    case EHOSTDOWN: return 64;
    case EHOSTUNREACH: return 65;
    case EALREADY: return EALREADY_;
    case EINPROGRESS: return EINPROGRESS_;
    case ESTALE: return 70;
    case EDQUOT: return 69;
    case ECANCELED: return ECANCELED_;
    case EOWNERDEAD: return EOWNERDEAD_;
    case ENOTRECOVERABLE: return 104;
    default: return EIO_;
  }
}

int open_flags_to_linux(int d, const char* host_path) {
  int l = d & O_ACCMODE_;
  if (d & O_NONBLOCK_) l |= O_NONBLOCK;
  if (d & O_APPEND_) l |= O_APPEND;
  if (d & O_NOFOLLOW_) l |= O_NOFOLLOW;
  if (d & O_CREAT_) l |= O_CREAT;
  if (d & O_TRUNC_) l |= O_TRUNC;
  if (d & O_EXCL_) l |= O_EXCL;
  if (d & O_NOCTTY_) l |= O_NOCTTY;
  if (d & O_DIRECTORY_) l |= O_DIRECTORY;
  if (d & O_DSYNC_) l |= O_DSYNC;
  if (d & O_CLOEXEC_) l |= O_CLOEXEC;
  if (d & O_SYMLINK_) {
    // O_SYMLINK opens regular files normally. O_PATH would make fremovexattr
    // fail with EBADF when BrowserEngineKit marks a completed download syncable.
    // Keep O_NOFOLLOW even if a link replaces the file between lstat and open.
    l |= O_NOFOLLOW;
    struct stat st;
    if (!host_path || lstat(host_path, &st) != 0 || !S_ISREG(st.st_mode)) l |= O_PATH;
  }
  return l;
}

int32_t dev_from_linux(uint64_t dev) {
  // Linux: the major in bits 8..19, the minor in bits 0..7 and 20..31.
  uint32_t major = static_cast<uint32_t>((dev >> 8) & 0xfff);
  uint32_t minor = static_cast<uint32_t>((dev & 0xff) | ((dev >> 12) & 0xfff00));
  // Darwin keeps 8 bits of major and 24 of minor; no device here has a major over 255.
  return static_cast<int32_t>(((major & 0xff) << 24) | (minor & 0xffffff));
}

void stat_from_linux(const struct ::stat& s, stat64_* o) {
  *o = {};
  o->dev = static_cast<int32_t>(s.st_dev);
  o->mode = static_cast<uint16_t>(s.st_mode);
  o->nlink = static_cast<uint16_t>(s.st_nlink);
  o->ino = s.st_ino;
  // The guest owner (apply_guest_mode), not the host's.
  o->uid = s.st_uid;
  o->gid = s.st_gid;
  o->rdev = dev_from_linux(s.st_rdev);
  o->atime = {s.st_atim.tv_sec, s.st_atim.tv_nsec};
  o->mtime = {s.st_mtim.tv_sec, s.st_mtim.tv_nsec};
  o->ctime = {s.st_ctim.tv_sec, s.st_ctim.tv_nsec};
  o->birthtime = o->ctime;
  o->size = s.st_size;
  o->blocks = s.st_blocks;
  o->blksize = static_cast<int32_t>(s.st_blksize);
}


namespace {
constexpr const char* kModeAttr = "user.idroid.mode";
constexpr const char* kOwnerAttr = "user.idroid.owner";
constexpr const char* kFlagsAttr = "user.idroid.flags";

// Per-thread xattr metadata cache keyed by (st_dev, st_ino, st_ctim, is_link, shared_xattr_gen).
// Linux updates st_ctim at coarse clock-tick granularity, so successive metadata writes within
// the same tick can leave st_ctim unchanged; the shared generation counter ensures concurrent
// mutations from other threads, forked processes, or separate runs invalidate stale entries.
struct XattrMetaEntry {
  uint64_t dev;
  uint64_t ino;
  int64_t ctim_sec;
  int64_t ctim_nsec;
  uint64_t gen;
  uint32_t uid;
  uint32_t gid;
  uint32_t flags;
  uint16_t mode;
  uint8_t valid;     // 1 = populated
  uint8_t bitflags;  // bit 0: has_owner, bit 1: has_mode, bit 2: is_link
};
constexpr size_t kXattrCacheSize = 128;
thread_local XattrMetaEntry t_xattr_cache[kXattrCacheSize]{};
std::atomic<uint64_t>* g_xattr_gen = nullptr;

inline uint64_t xattr_gen_load() {
  return g_xattr_gen ? g_xattr_gen->load(std::memory_order_acquire) : 0;
}

inline size_t xattr_slot(uint64_t dev, uint64_t ino) {
  uint64_t h = (dev * 0x9e3779b97f4a7c15ull) ^ (ino * 0xbf58476d1ce4e5b9ull);
  h ^= h >> 30;
  return static_cast<size_t>(h) & (kXattrCacheSize - 1);
}
}

void init_xattr_cache(std::atomic<uint64_t>* shared_gen) {
  g_xattr_gen = shared_gen;
}

void invalidate_xattr_cache() {
  if (!g_xattr_gen) return;
  uint64_t n = g_xattr_gen->fetch_add(1, std::memory_order_acq_rel) + 1;
  if (n == 0) g_xattr_gen->fetch_add(1, std::memory_order_acq_rel);
}

int set_guest_mode(const char* host_path, int fd, uint32_t mode, bool follow) {
  if (host_path ? is_macos_sealed_host_path(host_path) : is_macos_sealed_fd(fd)) return EROFS_;
  struct ::stat st;
  int r = fd >= 0 ? fstat(fd, &st) : (follow ? stat(host_path, &st) : lstat(host_path, &st));
  if (r != 0) return err(errno);
  if (S_ISLNK(st.st_mode)) return 0;  // symlink modes do not matter on Linux
  uint32_t perms = mode & 07777;
  uint32_t host_perms = (perms & 0777) | (S_ISDIR(st.st_mode) ? 0700 : 0600);
  r = fd >= 0 ? fchmod(fd, host_perms) : chmod(host_path, host_perms);
  if (r != 0) return err(errno);
  uint16_t v = static_cast<uint16_t>(perms);
  if (host_perms != perms) {
    if (fd >= 0) fsetxattr(fd, kModeAttr, &v, 2, 0);
    else setxattr(host_path, kModeAttr, &v, 2, 0);
  } else {
    if (fd >= 0) fremovexattr(fd, kModeAttr);
    else removexattr(host_path, kModeAttr);
  }
  invalidate_xattr_cache();
  return 0;
}

// Files on the immutable System volume or /dev never carry user.idroid.* xattrs and are
// always owned by root (0:0) with host permissions and flags == 0. Skipping xattr queries
// on them avoids three getxattr syscalls per stat/getattrlist during LaunchServices and
// dyld scans.
bool is_immutable_system_path(const char* host_path) {
  if (!host_path) return false;
  if (strncmp(host_path, "/dev/", 5) == 0 || strcmp(host_path, "/dev") == 0) return true;
  const char* root = path::root();
  size_t rl = path::root_len();
  if (!rl || strncmp(host_path, root, rl) != 0) return false;
  const char* rel = host_path + rl;
  if (rel[0] != '/') return false;
  auto match = [&](const char* prefix, size_t n) {
    return strncmp(rel, prefix, n) == 0 && (rel[n] == 0 || rel[n] == '/');
  };
  return match("/System", 7) || match("/Applications", 13) || match("/usr", 4) ||
         match("/bin", 4) || match("/sbin", 5);
}

int set_guest_flags(const char* host_path, int fd, uint32_t flags, bool follow) {
  if (host_path ? is_macos_sealed_host_path(host_path) : is_macos_sealed_fd(fd)) return EROFS_;
  struct ::stat st;
  int r = fd >= 0 ? fstat(fd, &st) : (follow ? stat(host_path, &st) : lstat(host_path, &st));
  if (r != 0) return err(errno);
  // Linux forbids user.* xattrs (EPERM) on anything other than regular files and directories
  // (sockets, FIFOs, symlinks, device nodes).
  if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode)) return 0;
  if (flags == 0) {
    if (fd >= 0) fremovexattr(fd, kFlagsAttr);
    else if (follow) removexattr(host_path, kFlagsAttr);
    else lremovexattr(host_path, kFlagsAttr);
    invalidate_xattr_cache();
    return 0;
  }
  r = fd >= 0 ? fsetxattr(fd, kFlagsAttr, &flags, 4, 0)
              : (follow ? setxattr(host_path, kFlagsAttr, &flags, 4, 0)
                        : lsetxattr(host_path, kFlagsAttr, &flags, 4, 0));
  if (r != 0 && errno != ENOTSUP && errno != EOPNOTSUPP) return err(errno);
  invalidate_xattr_cache();
  return 0;
}

bool g_macos_ssv = false;

bool is_macos_sealed_guest_path(const char* guest_path) {
  if (!g_macos_ssv || !guest_path) return false;
  auto pfx = [&](const char* s, size_t len) {
    return strncmp(guest_path, s, len) == 0 && (guest_path[len] == 0 || guest_path[len] == '/');
  };
  return (pfx("/System", 7) && !pfx("/System/Volumes/Data", 20)) ||
         pfx("/usr", 4) || pfx("/bin", 4) || pfx("/sbin", 5);
}

bool is_macos_sealed_host_path(const char* host_path) {
  if (!g_macos_ssv || !host_path) return false;
  const char* root = path::root();
  size_t rl = path::root_len();
  if (!rl || strncmp(host_path, root, rl) != 0) return false;
  const char* rel = host_path + rl;
  return rel[0] == '/' && is_macos_sealed_guest_path(rel);
}

bool is_macos_sealed_fd(int fd) {
  if (!g_macos_ssv || fd < 0) return false;
  char proc[32], buf[4096];
  snprintf(proc, sizeof proc, "/proc/self/fd/%d", fd);
  ssize_t n = readlink(proc, buf, sizeof buf - 1);
  if (n <= 0) return false;
  buf[n] = 0;
  return is_macos_sealed_host_path(buf);
}

uint32_t get_guest_flags(const char* host_path, int fd, bool follow) {
  char fd_buf[4096];
  const char* p = host_path;
  if (!p && fd >= 0) {
    char proc[32];
    snprintf(proc, sizeof proc, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(proc, fd_buf, sizeof fd_buf - 1);
    if (n > 0) {
      fd_buf[n] = 0;
      p = fd_buf;
    }
  }
  if (p && is_macos_sealed_host_path(p)) return 0x00080000u;  // SF_RESTRICTED
  if (p && is_immutable_system_path(p)) return 0;
  uint32_t flags = 0;
  ssize_t n = fd >= 0 ? fgetxattr(fd, kFlagsAttr, &flags, 4)
                      : (follow ? getxattr(host_path, kFlagsAttr, &flags, 4)
                                : lgetxattr(host_path, kFlagsAttr, &flags, 4));
  return n == 4 ? flags : 0;
}

// Without a recorded owner: the mobile user's home is mobile's (501), the rest root's.
uint32_t default_owner(const char* host_path, int fd) {
  char buf[4096];
  // A descriptor, or a file named through one (/proc/self/fd/N): where it is says whose.
  const bool through_fd = host_path && strncmp(host_path, "/proc/self/fd/", 14) == 0;
  if (!host_path || through_fd) {
    char link[64];
    if (!through_fd) snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(through_fd ? host_path : link, buf, sizeof buf - 1);
    if (n <= 0) return 0;
    buf[n] = 0;
    host_path = buf;
  }
  const char* jbm = strstr(host_path, "/private/var/jb/var/mobile");
  if (jbm && (jbm[26] == 0 || jbm[26] == '/')) return 501;
  const char* m = strstr(host_path, "/private/var/mobile");
  if (m && (m[19] == 0 || m[19] == '/')) return 501;
  const char* u = strstr(host_path, "/Users/");
  if (u && u[7] != 0 && strncmp(u + 7, "Shared", 6) != 0) return 501;
  return 0;
}

int set_owner(const char* host_path, int fd, uint32_t uid, uint32_t gid, bool follow, bool is_new) {
  if (host_path ? is_macos_sealed_host_path(host_path) : is_macos_sealed_fd(fd)) return EROFS_;
  uint32_t v[2] = {uid, gid};
  uint32_t def = default_owner(host_path, fd);
  int r;
  if (uid == def && gid == def) {
    if (is_new) return 0;
    r = fd >= 0 ? fremovexattr(fd, kOwnerAttr)
                : (follow ? removexattr(host_path, kOwnerAttr) : lremovexattr(host_path, kOwnerAttr));
    if (r != 0 && errno == ENODATA) return 0;  // none was recorded: it is the default already
  } else {
    r = fd >= 0 ? fsetxattr(fd, kOwnerAttr, v, 8, 0)
                : (follow ? setxattr(host_path, kOwnerAttr, v, 8, 0) : lsetxattr(host_path, kOwnerAttr, v, 8, 0));
  }
  // Linux forbids user.* xattrs (EPERM) on anything other than regular files and directories
  // (sockets, FIFOs, symlinks, device nodes). Callers already check guest credentials;
  // propagating EPERM from setxattr breaks callers that forward set_owner()
  // errors (such as setattrlist() with ATTR_CMN_OWNERID/ATTR_CMN_GRPID).
  if (r != 0 && errno == EPERM) {
    struct ::stat st;
    int sr = fd >= 0 ? fstat(fd, &st) : (follow ? stat(host_path, &st) : lstat(host_path, &st));
    if (sr == 0 && !S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode)) return 0;
    errno = EPERM;
  }
  // A file system without extended attributes keeps no owner, as it keeps no flags.
  if (r != 0 && errno != ENOTSUP && errno != EOPNOTSUPP) return err(errno);
  invalidate_xattr_cache();
  return 0;
}

void apply_guest_mode(struct ::stat& st, const char* host_path, int fd, bool follow,
                      bool need_owner, bool need_mode, uint32_t* flags_out) {
  // WebKit counts a body once while its Blobs entry has at least one record link.
  if (host_path && st.st_nlink && S_ISREG(st.st_mode) && strstr(host_path, "/Blobs/.idroid/")) {
    uint32_t links;
    ssize_t n = fd >= 0 ? fgetxattr(fd, kBlobLinks, &links, sizeof links)
                        : lgetxattr(host_path, kBlobLinks, &links, sizeof links);
    if (n == sizeof links) st.st_nlink = links;
  }
  if (!need_owner && !need_mode && !flags_out) return;
  if (host_path && is_macos_sealed_host_path(host_path)) {
    if (need_owner) st.st_uid = st.st_gid = 0;
    if (flags_out) *flags_out = 0x00080000u;  // SF_RESTRICTED
    return;
  }
  if (host_path && is_immutable_system_path(host_path)) {
    if (need_owner) st.st_uid = st.st_gid = 0;
    if (flags_out) *flags_out = 0;
    return;
  }
  const uint8_t is_link = S_ISLNK(st.st_mode) ? 4u : 0u;
  // Use the per-thread (dev, ino, ctime, shared_gen) cache for regular files/dirs/symlinks when
  // root-scoped cross-process invalidation is active and not macOS sealed.
  if (g_xattr_gen && (!g_macos_ssv || host_path != nullptr)) {
    const uint64_t gen = xattr_gen_load();
    XattrMetaEntry& ent = t_xattr_cache[xattr_slot(st.st_dev, st.st_ino)];
    const bool hit = ent.valid && ent.gen == gen && ent.dev == st.st_dev && ent.ino == st.st_ino &&
                     ent.ctim_sec == st.st_ctim.tv_sec && ent.ctim_nsec == st.st_ctim.tv_nsec &&
                     (ent.bitflags & 4u) == is_link;
    XattrMetaEntry cur{};
    if (hit) {
      cur = ent;
    } else {
      cur.dev = st.st_dev;
      cur.ino = st.st_ino;
      cur.ctim_sec = st.st_ctim.tv_sec;
      cur.ctim_nsec = st.st_ctim.tv_nsec;
      cur.bitflags = is_link;
      // Pin the inode via a private high descriptor (>= fileport::kPrivate) and verify
      // (st_dev, st_ino, st_ctim) against `st` so neither a concurrent rename nor a concurrent
      // dup2 can cache another inode's xattrs under `st`, and temporary pins never collide with
      // guest low descriptors.
      int pin = -1;
      bool pin_sync = false;
      char pin_path[64];
      const char* probe_path = host_path;
      int probe_fd = fd;
      bool probe_follow = follow;
      bool cacheable = false;
      if (fd >= 0) {
        pin = private_fd::acquire_dup(fd, &pin_sync);
        if (pin >= 0) {
          struct ::stat pst{};
          if (fstat(pin, &pst) == 0 && pst.st_dev == st.st_dev && pst.st_ino == st.st_ino &&
              pst.st_ctim.tv_sec == st.st_ctim.tv_sec &&
              pst.st_ctim.tv_nsec == st.st_ctim.tv_nsec) {
            probe_fd = pin;
            cacheable = true;
          } else {
            private_fd::release(pin, pin_sync);
            pin = -1;
            pin_sync = false;
          }
        }
      } else if (host_path) {
        pin = private_fd::acquire_path(host_path, O_PATH | O_CLOEXEC | (follow ? 0 : O_NOFOLLOW),
                                       &pin_sync);
        if (pin >= 0) {
          struct ::stat pst{};
          if (fstat(pin, &pst) == 0 && pst.st_dev == st.st_dev && pst.st_ino == st.st_ino &&
              pst.st_ctim.tv_sec == st.st_ctim.tv_sec &&
              pst.st_ctim.tv_nsec == st.st_ctim.tv_nsec) {
            snprintf(pin_path, sizeof pin_path, "/proc/self/fd/%d", pin);
            probe_path = pin_path;
            probe_fd = -1;
            probe_follow = true;
            cacheable = true;
          } else {
            private_fd::release(pin, pin_sync);
            pin = -1;
            pin_sync = false;
          }
        }
      }
      char list_buf[256];
      const ssize_t ln = probe_fd >= 0 ? flistxattr(probe_fd, list_buf, sizeof list_buf)
                                       : (probe_follow ? listxattr(probe_path, list_buf, sizeof list_buf)
                                                       : llistxattr(probe_path, list_buf, sizeof list_buf));
      bool check_owner = false, check_mode = false, check_flags = false;
      if (ln > 0) {
        const char* p = list_buf;
        const char* end = list_buf + ln;
        while (p < end) {
          const size_t len = strnlen(p, static_cast<size_t>(end - p));
          if (len == 17 && memcmp(p, kOwnerAttr, 17) == 0) check_owner = true;
          else if (len == 16 && memcmp(p, kModeAttr, 16) == 0) check_mode = true;
          else if (len == 17 && memcmp(p, kFlagsAttr, 17) == 0) check_flags = true;
          p += len + 1;
        }
      } else if (ln < 0 && errno == ERANGE) {
        check_owner = check_mode = check_flags = true;
      }
      if (check_owner) {
        uint32_t own[2];
        ssize_t on = probe_fd >= 0 ? fgetxattr(probe_fd, kOwnerAttr, own, 8)
                                   : (probe_follow ? getxattr(probe_path, kOwnerAttr, own, 8)
                                                   : lgetxattr(probe_path, kOwnerAttr, own, 8));
        if (on == 8) {
          cur.uid = own[0];
          cur.gid = own[1];
          cur.bitflags |= 1u;
        }
      }
      if (check_mode && !is_link) {
        uint16_t v;
        ssize_t mn = probe_fd >= 0 ? fgetxattr(probe_fd, kModeAttr, &v, 2)
                                   : (probe_follow ? getxattr(probe_path, kModeAttr, &v, 2)
                                                   : lgetxattr(probe_path, kModeAttr, &v, 2));
        if (mn == 2) {
          cur.mode = v;
          cur.bitflags |= 2u;
        }
      }
      if (check_flags) {
        uint32_t fl = 0;
        ssize_t fn = probe_fd >= 0 ? fgetxattr(probe_fd, kFlagsAttr, &fl, 4)
                                   : (probe_follow ? getxattr(probe_path, kFlagsAttr, &fl, 4)
                                                   : lgetxattr(probe_path, kFlagsAttr, &fl, 4));
        if (fn == 4) cur.flags = fl;
      }
      if (pin >= 0) private_fd::release(pin, pin_sync);
      // Only commit to cache if the inode stayed pinned and no concurrent write invalidated gen.
      if (cacheable && xattr_gen_load() == gen) {
        cur.valid = 1;
        cur.gen = gen;
        ent = cur;
      }
    }
    if (need_owner) {
      if (cur.bitflags & 1u) {
        st.st_uid = cur.uid;
        st.st_gid = cur.gid;
      } else {
        st.st_uid = st.st_gid = default_owner(host_path, fd);
      }
    }
    if (need_mode && !is_link && (cur.bitflags & 2u)) {
      st.st_mode = (st.st_mode & S_IFMT) | (cur.mode & 07777);
    }
    if (flags_out) *flags_out = cur.flags;
    return;
  }
  if (need_owner) {
    uint32_t own[2];
    ssize_t on = fd >= 0 ? fgetxattr(fd, kOwnerAttr, own, 8)
                         : (follow ? getxattr(host_path, kOwnerAttr, own, 8) : lgetxattr(host_path, kOwnerAttr, own, 8));
    if (on == 8) {
      st.st_uid = own[0];
      st.st_gid = own[1];
    } else {
      st.st_uid = st.st_gid = default_owner(host_path, fd);
    }
  }
  if (need_mode && !S_ISLNK(st.st_mode)) {
    uint16_t v;
    ssize_t n = fd >= 0 ? fgetxattr(fd, kModeAttr, &v, 2)
                        : (follow ? getxattr(host_path, kModeAttr, &v, 2) : lgetxattr(host_path, kModeAttr, &v, 2));
    if (n == 2) st.st_mode = (st.st_mode & S_IFMT) | (v & 07777);
  }
  if (flags_out) *flags_out = get_guest_flags(host_path, fd, follow);
}
}  // namespace idroid::darwin
