// SPDX-License-Identifier: GPL-3.0-or-later

// The kernel's file system events, from Linux's fanotify: the process that asks for them (fseventsd)
// watches the whole file system the root is on, with a thread of its own, and no call of any program
// is slower for it. What the VM's own programs write (files put in from the Mac) is told as well.
//
// The numbers and the records' layout are those of XNU's bsd/sys/fsevents.h and what its
// /dev/fsevents gives a reader: int32 type, int32 pid, then arguments of a 16-bit type, a 16-bit size
// and that many bytes: the path (with its NUL), the file's identity, for a rename both again of the
// new name, the time, and a last 16-bit mark. A read gives whole records only, so each packet of the
// socket below holds whole ones.
#include "fsevents.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/fanotify.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <mutex>
#include <string>
#include <unordered_map>

#include "commpage.h"
#include "darwin.h"
#include "log.h"
#include "path.h"
#include "proc.h"
#include "signals.h"
#include "vm.h"

namespace idroid::fsevents {
namespace {
namespace d = idroid::darwin;
using trap::Sys;

template <class T> T* gp(uint64_t addr) { return reinterpret_cast<T*>(addr); }

enum Type : int32_t {
  kCreateFile = 0, kDelete = 1, kStatChanged = 2, kRename = 3, kContentModified = 4, kCreateDir = 7,
  kTypes = 16, kDropped = 999,
};
enum Arg : uint16_t {
  kString = 2, kInt64 = 5, kIno = 7, kUid = 8, kDev = 9, kMode = 0xa, kGid = 0xb, kFinfo = 0xc, kDone = 0xb33f,
};

// What a descriptor that FSEVENTS_CLONE gave wants to hear.
struct Watch {
  ino_t guest_ino;  // the guest's end: its number may be another's by now, or the guest's copy of it
  int fd;           // ours
  int fan;
  bool wants[kTypes];
  std::atomic<bool> compact{false};
  std::atomic<uint64_t> last_time{0};
};
constexpr int kMaxWatches = 8;  // as XNU
std::mutex g_lock;
Watch* g_watches[kMaxWatches];
pid_t g_pid;  // whose they are: a child has its parent's descriptors at most

struct Record {
  std::string bytes;
  void raw(const void* p, size_t n) { bytes.append(static_cast<const char*>(p), n); }
  template <class T> void arg(uint16_t type, T value) {
    const uint16_t size = sizeof value;
    raw(&type, 2), raw(&size, 2), raw(&value, size);
  }
  void string(const std::string& s) {
    const uint16_t type = kString, size = static_cast<uint16_t>(s.size() + 1);
    raw(&type, 2), raw(&size, 2), raw(s.c_str(), size);
  }
};

// The name of a changed file, and what it is, or was: `st` is zeroes for one that is gone.
struct File {
  std::string guest, host;
  struct stat st{};
};

void put_file(Record& r, const File& f, bool compact) {
  r.string(f.guest);
  const int32_t dev = trap::volume_dev(f.host.c_str());
  const uint64_t ino = f.st.st_ino;
  const int32_t mode = static_cast<int32_t>(f.st.st_mode);  // (the same bits as Darwin's)
  const uint32_t uid = f.st.st_uid;
  if (compact) {
    struct { uint64_t ino; int32_t dev, mode; uint32_t uid, document; } info = {ino, dev, mode, uid, 0};
    static_assert(sizeof info == 24);
    r.arg(kFinfo, info);
  } else {
    r.arg(kDev, dev), r.arg(kIno, ino), r.arg(kMode, mode), r.arg(kUid, uid), r.arg(kGid, uint32_t{f.st.st_gid});
  }
}

class Reader {
 public:
  Reader(Watch* w, int mount) : w_(w), mount_(mount), root_(path::root()) {
    if (root_ == "/") root_.clear();
    clock_gettime(CLOCK_REALTIME_COARSE, &start_);
  }

  void run() {
    alignas(fanotify_event_metadata) static thread_local char buf[64 * 1024];
    while (true) {
      pollfd p[2] = {{w_->fan, POLLIN, 0}, {w_->fd, 0, 0}};
      if (poll(p, 2, -1) < 0 && errno != EINTR) return;
      if (p[1].revents & (POLLHUP | POLLERR)) return;
      if (!(p[0].revents & POLLIN)) continue;
      usleep(10000);  // XNU too lets events gather for so long before it wakes the reader
      const ssize_t n = read(w_->fan, buf, sizeof buf);
      if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
      if (n <= 0) return;
      int left = static_cast<int>(n);
      folders_.clear();
      for (auto* m = reinterpret_cast<fanotify_event_metadata*>(buf); FAN_EVENT_OK(m, left); m = FAN_EVENT_NEXT(m, left))
        event(*m);
      if (!flush()) return;
    }
  }

 private:
  // The file a fanotify record names: the folder's handle, and the name in it.
  bool file_of(const fanotify_event_info_fid* fid, File* f) {
    auto* handle = reinterpret_cast<const file_handle*>(fid->handle);
    const char* name = reinterpret_cast<const char*>(handle->f_handle) + handle->handle_bytes;
    std::string key(reinterpret_cast<const char*>(handle), sizeof *handle + handle->handle_bytes);
    auto [it, fresh] = folders_.try_emplace(std::move(key));
    if (fresh) {
      const int fd = open_by_handle_at(mount_, const_cast<file_handle*>(handle), O_PATH | O_CLOEXEC);
      if (fd >= 0) {
        char link[48], host[path::kMax];
        snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
        const ssize_t n = readlink(link, host, sizeof host);
        struct stat st;
        if (n > 0 && n < static_cast<ssize_t>(sizeof host) && fstat(fd, &st) == 0 && st.st_nlink) it->second.assign(host, n);
        close(fd);
      }
    }
    const std::string& folder = it->second;
    if (folder.compare(0, root_.size(), root_) || (folder.size() > root_.size() && folder[root_.size()] != '/')) return false;
    f->host = folder;
    if (strcmp(name, ".")) f->host += '/', f->host += name;
    f->guest = f->host.substr(root_.size());
    if (f->guest.empty()) f->guest = "/";
    if (f->guest.size() >= 1024) return false;  // Darwin's PATH_MAX
    if (lstat(f->host.c_str(), &f->st)) f->st = {};
    return true;
  }

  void event(const fanotify_event_metadata& m) {
    if (m.vers != FANOTIFY_METADATA_VERSION) return;
    if (m.mask & FAN_Q_OVERFLOW) {
      Record r;
      const int32_t head[2] = {kDropped, 0};
      const uint16_t done = kDone;
      r.raw(head, sizeof head), r.raw(&done, 2);
      send(r);
      return;
    }
    File file, renamed;
    bool have_file = false, have_renamed = false;
    auto* at = reinterpret_cast<const char*>(&m) + m.metadata_len;
    auto* end = reinterpret_cast<const char*>(&m) + m.event_len;
    while (at + sizeof(fanotify_event_info_header) <= end) {
      auto* info = reinterpret_cast<const fanotify_event_info_header*>(at);
      if (!info->len) break;
      auto* fid = reinterpret_cast<const fanotify_event_info_fid*>(at);
      if (info->info_type == FAN_EVENT_INFO_TYPE_DFID_NAME || info->info_type == FAN_EVENT_INFO_TYPE_OLD_DFID_NAME)
        have_file = file_of(fid, &file);
      else if (info->info_type == FAN_EVENT_INFO_TYPE_NEW_DFID_NAME)
        have_renamed = file_of(fid, &renamed);
      at += info->len;
    }
    const int32_t guest = proc::guest_pid_of(m.pid);
    const int32_t pid = guest > 0 ? guest : 0;
    const bool dir = m.mask & FAN_ONDIR;
    if (m.mask & FAN_RENAME) {
      if (dir) folders_.clear();
      // Moved into the root or out of it (the VM's own programs do): made there, or gone.
      if (have_file && have_renamed) tell(kRename, pid, file, &renamed);
      else if (have_renamed) tell(dir ? kCreateDir : kCreateFile, pid, renamed);
      else if (have_file) tell(kDelete, pid, file);
      return;
    }
    if (!have_file) return;
    // Events of one file that wait are one record of fanotify's.
    if (m.mask & FAN_CREATE) tell(dir ? kCreateDir : kCreateFile, pid, file);
    if ((m.mask & FAN_CLOSE_WRITE) && written(file.st)) tell(kContentModified, pid, file);
    if ((m.mask & FAN_ATTRIB) && file.st.st_ino && !(m.mask & (FAN_CREATE | FAN_DELETE))) tell(kStatChanged, pid, file);
    if ((m.mask & FAN_DELETE) && !file.st.st_ino) tell(kDelete, pid, file);
  }

  // Whether a file that was open for writing has been written: XNU tells of those only.
  bool written(const struct stat& st) {
    if (!st.st_ino || st.st_mtim.tv_sec < start_.tv_sec) return false;
    if (seen_.size() > 4096) seen_.clear();
    const uint64_t now = static_cast<uint64_t>(st.st_mtim.tv_sec) * 1000000000 + st.st_mtim.tv_nsec;
    uint64_t& last = seen_[st.st_ino];
    if (last == now) return false;
    last = now;
    return true;
  }

  void tell(Type type, int32_t pid, const File& file, const File* to = nullptr) {
    if (!w_->wants[type]) return;
    Record r;
    const int32_t head[2] = {type, pid};
    const bool compact = w_->compact.load(std::memory_order_relaxed);
    r.raw(head, sizeof head);
    File was = file;
    if (to && !was.st.st_ino) was.st = to->st;  // (what was renamed is what the new name names)
    put_file(r, was, compact);
    if (to) put_file(r, *to, compact);
    const uint64_t now = commpage::absolute_time();
    w_->last_time.store(now, std::memory_order_relaxed);
    r.arg(kInt64, now);
    const uint16_t done = kDone;
    r.raw(&done, 2);
    send(r);
  }

  void send(const Record& r) {
    if (!batch_.empty() && batch_.size() + r.bytes.size() > 2048) flush();  // the least a reader may ask for
    batch_ += r.bytes;
  }
  bool flush() {
    if (batch_.empty()) return !gone_;
    // This waits where the reader is slow; fanotify's queue then fills, and says so.
    if (::send(w_->fd, batch_.data(), batch_.size(), MSG_NOSIGNAL) < 0 && errno != EINTR) gone_ = true;
    batch_.clear();
    return !gone_;
  }

  Watch* w_;
  int mount_;
  std::string root_, batch_;
  bool gone_ = false;
  timespec start_{};
  std::unordered_map<std::string, std::string> folders_;
  std::unordered_map<ino_t, uint64_t> seen_;
};

int above_guest(int fd) {
  if (fd < 0) return -1;
  const int high = fcntl(fd, F_DUPFD_CLOEXEC, 900);
  close(fd);
  return high;
}

void* watch_main(void* arg) {
  Watch* w = static_cast<Watch*>(arg);
  const int mount = above_guest(open(path::root(), O_RDONLY | O_DIRECTORY | O_CLOEXEC));
  {
    Reader reader(w, mount);
    if (mount >= 0 && w->fan >= 0) reader.run();
    else for (pollfd p{w->fd, 0, 0}; !(p.revents & (POLLHUP | POLLERR));) poll(&p, 1, -1);
  }
  close(mount), close(w->fan), close(w->fd);
  std::lock_guard<std::mutex> hold(g_lock);
  for (auto& slot : g_watches)
    if (slot == w) slot = nullptr;
  delete w;
  return nullptr;
}

Sys clone(uint64_t arg) {
  struct { uint64_t list; int32_t count, depth; uint64_t fd; } ask;
  if (!arg || !vm::range_in_guest(arg, sizeof ask)) return Sys::fail(d::EFAULT_);
  memcpy(&ask, gp<void>(arg), sizeof ask);
  if (ask.count < 1 || ask.count > 4096) return Sys::fail(d::EINVAL_);
  if (!vm::range_in_guest(ask.list, ask.count) || !vm::range_in_guest(ask.fd, 4)) return Sys::fail(d::EFAULT_);
  std::lock_guard<std::mutex> hold(g_lock);
  if (g_pid != getpid()) memset(g_watches, 0, sizeof g_watches), g_pid = getpid();
  Watch** slot = nullptr;
  for (auto& s : g_watches)
    if (!s && !slot) slot = &s;
  if (!slot) return Sys::fail(d::ENOSPC_);
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair)) return Sys::fail(d::err(errno));
  Watch* w = new Watch{};
  struct stat st{};
  fstat(pair[0], &st);
  w->guest_ino = st.st_ino;
  w->fd = above_guest(pair[1]);
  for (int i = 0; i < kTypes && i < ask.count; ++i) w->wants[i] = gp<int8_t>(ask.list)[i] == 1;
  w->fan = above_guest(static_cast<int>(fanotify_init(FAN_CLASS_NOTIF | FAN_CLOEXEC | FAN_NONBLOCK | FAN_REPORT_DFID_NAME, O_RDONLY)));
  if (w->fan < 0 || fanotify_mark(w->fan, FAN_MARK_ADD | FAN_MARK_FILESYSTEM,
                                  FAN_CREATE | FAN_DELETE | FAN_RENAME | FAN_CLOSE_WRITE | FAN_ATTRIB | FAN_ONDIR,
                                  AT_FDCWD, path::root())) {
    // (A container without the privilege, as the tests': no events then.)
    logf("ikernel: no file system events: %s", strerror(errno));
    if (w->fan >= 0) close(w->fan);
    w->fan = -1;
  }
  pthread_t t;
  if (w->fd < 0 || create_host_thread(&t, nullptr, watch_main, w)) {
    close(pair[0]), close(w->fd), close(w->fan);
    delete w;
    return Sys::fail(d::ENOMEM_);
  }
  pthread_detach(t);
  *slot = w;
  memcpy(gp<void>(ask.fd), &pair[0], 4);
  return Sys::ok();
}

}  // namespace

bool handle_ioctl(int fd, uint32_t cmd, uint64_t arg, Sys* out) {
  switch (cmd) {
    case 0x80187301u:  // FSEVENTS_CLONE: struct fsevent_clone_args
      *out = clone(arg);
      return true;
    case 0x800c7364u:  // FSEVENTS_DEVICE_FILTER: volumes left out. All of the guest's are one here.
    case 0x20007365u:  // FSEVENTS_WANT_COMPACT_EVENTS
    case 0x20007366u:  // FSEVENTS_WANT_EXTENDED_INFO: flags for records that were joined; none is
    case 0x40087367u:  // FSEVENTS_GET_CURRENT_ID
    case 0x80047368u:  // FSEVENTS_UNMOUNT_PENDING_ACK
      break;
    default: return false;
  }
  struct stat st;
  if (fstat(fd, &st)) {
    *out = Sys::fail(d::EBADF_);
    return true;
  }
  std::lock_guard<std::mutex> hold(g_lock);
  Watch* w = nullptr;
  if (g_pid == getpid())
    for (Watch* each : g_watches)
      if (each && each->guest_ino == st.st_ino) w = each;
  if (!w) return false;
  *out = Sys::ok();
  if (cmd == 0x20007365u) w->compact = true;
  if (cmd == 0x40087367u) {
    if (!arg || !vm::range_in_guest(arg, 8)) *out = Sys::fail(d::EFAULT_);
    else *gp<uint64_t>(arg) = w->last_time.load();
  }
  if (cmd == 0x80047368u) *out = Sys::fail(d::EINVAL_);
  return true;
}

}  // namespace idroid::fsevents
