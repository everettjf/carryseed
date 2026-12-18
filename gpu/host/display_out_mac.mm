// SPDX-License-Identifier: GPL-3.0-or-later

// The Mac's display out (display_out.hpp): a CAMetalLayer in a Core Animation context of this
// process's, which the library draws the guest's presents into (rvg_macos_set_metal_layer) and
// the Mac app shows in its window by the context's ID (a CALayerHost). CAContext is QuartzCore's
// private class for a layer tree another process shows; its interface here is only what is used.
//
// The link is a Unix stream socket this process listens on, one app at a time, 16-byte packets:
//   to the app:   'IDCX' context ID, width, height   (at connect, and when the size changes)
//                 'IDLV' live (1: the layer shows the guest's picture; 0: the app shows its own)
//                 'IDFR' pictures drawn, in so many milliseconds (about once a second, while they come)
//   from the app: 'IDSH' showing (1: its window is on screen)
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#include <dispatch/dispatch.h>

#include <errno.h>
#include <mach/mach_time.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include <atomic>
#include <mutex>
#include <thread>

#include "display_out.hpp"
#include "reims_vgpu.h"

typedef uint32_t CGSConnectionID;
extern "C" CGSConnectionID CGSMainConnectionID(void);

@interface CAContext : NSObject
+ (instancetype)contextWithCGSConnection:(CGSConnectionID)connection options:(NSDictionary*)options;
@property(readonly) uint32_t contextId;
@property(strong) CALayer* layer;
@end

namespace {
constexpr uint32_t kContext = 0x49444358;  // 'IDCX'
constexpr uint32_t kLive = 0x49444c56;     // 'IDLV'
constexpr uint32_t kShowing = 0x49445348;  // 'IDSH'
constexpr uint32_t kRate = 0x49444652;     // 'IDFR'

bool send_packet(int fd, uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
  const uint32_t words[4] = {a, b, c, d};
  return fd >= 0 && send(fd, words, sizeof words, MSG_DONTWAIT) == static_cast<ssize_t>(sizeof words);
}

uint64_t monotonic_raw_ns() {
  struct timespec ts {};
  clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
  return static_cast<uint64_t>(ts.tv_sec) * 1000000000ull + static_cast<uint64_t>(ts.tv_nsec);
}

}  // namespace

struct DisplayOut::Impl {
  void (*say)(const char* fmt, ...);
  CAContext* context = nil;
  CAMetalLayer* layer = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  CVDisplayLinkRef display_link = nullptr;
#pragma clang diagnostic pop
  int listener = -1;
  std::mutex lock;
  int app = -1;  // lock held
  std::atomic<bool> showing{false};
  std::atomic<bool> link_running{false};
  std::atomic<bool> start_pending{false};
  std::atomic<bool> pause_pending{false};
  std::atomic<uint64_t> last_present_ns{0};
  bool live = false;  // lock held
  uint32_t drawn = 0;  // pictures since `drawn_since_ns` (the present lock's, gpu-host.cpp)
  uint64_t drawn_since_ns = 0;

  void set_vsync_active(bool active) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (display_link) {
      if (active) {
        if (!link_running.exchange(true, std::memory_order_acq_rel)) {
          CVDisplayLinkStart(display_link);
        }
      } else {
        if (link_running.exchange(false, std::memory_order_acq_rel)) {
          CVDisplayLinkStop(display_link);
        }
      }
    }
#pragma clang diagnostic pop
    if (!active) rvg_macos_note_vsync(0, 0);
  }

  void ensure_vsync_running() {
    if (!showing.load(std::memory_order_acquire) || link_running.load(std::memory_order_acquire)) return;
    if (start_pending.exchange(true, std::memory_order_acq_rel)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
      {
        std::lock_guard<std::mutex> hold(lock);
        if (showing.load(std::memory_order_acquire)) set_vsync_active(true);
      }
      start_pending.store(false, std::memory_order_release);
    });
  }

  void pause_vsync_if_idle() {
    {
      std::lock_guard<std::mutex> hold(lock);
      const uint64_t now_raw = monotonic_raw_ns();
      const uint64_t last = last_present_ns.load(std::memory_order_relaxed);
      if (link_running.load(std::memory_order_acquire) && now_raw > last && now_raw - last > 1'900'000'000ull) {
        set_vsync_active(false);
      }
    }
    pause_pending.store(false, std::memory_order_release);
  }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  static CVReturn on_display_vsync(CVDisplayLinkRef, const CVTimeStamp* now_ts, const CVTimeStamp* out_ts,
                                   CVOptionFlags, CVOptionFlags*, void* ctx) {
    static mach_timebase_info_data_t tb = [] {
      mach_timebase_info_data_t info{1, 1};
      mach_timebase_info(&info);
      if (!info.numer) info.numer = 1;
      if (!info.denom) info.denom = 1;
      return info;
    }();
    if (!out_ts || !(out_ts->flags & kCVTimeStampHostTimeValid)) return kCVReturnSuccess;
    const uint64_t now_ticks = mach_absolute_time();
    const uint64_t now_raw = monotonic_raw_ns();
    const int64_t dt_ticks = static_cast<int64_t>(out_ts->hostTime) - static_cast<int64_t>(now_ticks);
    const int64_t dt_ns = (dt_ticks * static_cast<int64_t>(tb.numer)) / static_cast<int64_t>(tb.denom);
    if (dt_ns <= -50'000'000 || dt_ns >= 100'000'000) return kCVReturnSuccess;
    uint64_t period_ns = 0;
    if ((out_ts->flags & kCVTimeStampVideoRefreshPeriodValid) && out_ts->videoTimeScale > 0 &&
        out_ts->videoRefreshPeriod > 0) {
      period_ns = static_cast<uint64_t>(out_ts->videoRefreshPeriod) * 1000000000ull /
                  static_cast<uint64_t>(out_ts->videoTimeScale);
    }
    const uint64_t target_ns = dt_ns >= 0
        ? now_raw + static_cast<uint64_t>(dt_ns)
        : (now_raw > static_cast<uint64_t>(-dt_ns) ? now_raw - static_cast<uint64_t>(-dt_ns) : 0);
    if (target_ns > 0) rvg_macos_note_vsync(target_ns, period_ns);
    if (ctx) {
      auto* d = static_cast<Impl*>(ctx);
      const uint64_t last = d->last_present_ns.load(std::memory_order_relaxed);
      if (now_raw > last && now_raw - last > 2'000'000'000ull &&
          !d->pause_pending.exchange(true, std::memory_order_acq_rel)) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
          d->pause_vsync_if_idle();
        });
      }
    }
    return kCVReturnSuccess;
  }
#pragma clang diagnostic pop

  void serve() {
    for (;;) {
      const int fd = accept(listener, nullptr, nullptr);
      if (fd < 0) {
        if (errno == EINTR) continue;
        say("the display: accept: %s", strerror(errno));
        return;
      }
      int on = 1;
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
      {
        std::lock_guard<std::mutex> hold(lock);
        if (app >= 0) close(app);
        app = fd;
        send_packet(fd, kContext, context.contextId, static_cast<uint32_t>(layer.drawableSize.width),
                    static_cast<uint32_t>(layer.drawableSize.height));
        send_packet(fd, kLive, live, 0, 0);
      }
      say("the display: the app connected (context %u)", context.contextId);
      uint32_t words[4];
      for (;;) {
        size_t got = 0;
        while (got < sizeof words) {
          const ssize_t n = recv(fd, reinterpret_cast<char*>(words) + got, sizeof words - got, 0);
          if (n <= 0) break;
          got += static_cast<size_t>(n);
        }
        if (got < sizeof words) break;
        if (words[0] == kShowing) {
          const bool now = words[1] != 0;
          if (showing.exchange(now) != now) {
            if (now) last_present_ns.store(monotonic_raw_ns(), std::memory_order_relaxed);
            std::lock_guard<std::mutex> hold(lock);
            set_vsync_active(now);
            say("the display: the app %s", now ? "shows it" : "hides it");
          }
        }
      }
      std::lock_guard<std::mutex> hold(lock);
      if (app == fd) {
        app = -1;
        showing.store(false);
        set_vsync_active(false);
        say("the display: the app is gone");
      }
      close(fd);
    }
  }
};

DisplayOut::DisplayOut(void (*say)(const char* fmt, ...)) : impl_(new Impl) { impl_->say = say; }

DisplayOut::~DisplayOut() = default;

bool DisplayOut::start(uint32_t width, uint32_t height, const std::string& socket_path) {
  Impl& d = *impl_;
  @autoreleasepool {
    d.context = [CAContext contextWithCGSConnection:CGSMainConnectionID() options:@{}];
    if (!d.context) {
      d.say("the display: no Core Animation context");
      return false;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    d.layer = [CAMetalLayer layer];
    d.layer.anchorPoint = CGPointZero;
    d.layer.bounds = CGRectMake(0, 0, width, height);
    d.layer.contentsScale = 1;
    d.layer.drawableSize = CGSizeMake(width, height);
    d.layer.opaque = YES;
    d.layer.maximumDrawableCount = 2;
    // The layer lives in a remote CAContext composited tear-free by WindowServer on hardware vsync,
    // and iOS RefreshGrid is already phase-locked via CVDisplayLink. Disabling Metal-side display
    // sync removes ~20 ms of double-vsync queueing latency (26 ms -> 5 ms p50 to WindowServer).
    d.layer.displaySyncEnabled = NO;
    d.context.layer = d.layer;
    [CATransaction commit];
    [CATransaction flush];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (CVDisplayLinkCreateWithActiveCGDisplays(&d.display_link) == kCVReturnSuccess && d.display_link) {
      CVDisplayLinkSetOutputCallback(d.display_link, Impl::on_display_vsync, &d);
    }
#pragma clang diagnostic pop
  }
  sockaddr_un addr = {};
  addr.sun_family = AF_UNIX;
  if (socket_path.size() >= sizeof addr.sun_path) return false;
  memcpy(addr.sun_path, socket_path.c_str(), socket_path.size() + 1);
  unlink(addr.sun_path);
  d.listener = socket(AF_UNIX, SOCK_STREAM, 0);
  if (d.listener < 0 || bind(d.listener, reinterpret_cast<sockaddr*>(&addr), sizeof addr) != 0 ||
      listen(d.listener, 2) != 0) {
    d.say("the display: cannot listen on %s: %s", addr.sun_path, strerror(errno));
    return false;
  }
  width_ = width;
  height_ = height;
  std::thread([&d] { d.serve(); }).detach();
  d.say("the display: context %u, %ux%u, app link %s", d.context.contextId, width, height, addr.sun_path);
  return true;
}

void DisplayOut::prewarm() {
  // Warm up Metal's driver and default device asynchronously while the Linux guest boots so
  // rvg_graphics_device_create at kHello does not stall waiting for first-time Metal init.
  std::thread([] {
    @autoreleasepool {
      id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
      (void)dev;
    }
  }).detach();
}

void* DisplayOut::window() const { return (__bridge void*)impl_->layer; }

bool DisplayOut::showing() { return impl_->showing.load(); }

// Live is told by the copy notice (set_live); this counts the pictures, for the app's status.
void DisplayOut::note_presented() {
  Impl& d = *impl_;
  const uint64_t now_ns = monotonic_raw_ns();
  d.last_present_ns.store(now_ns, std::memory_order_relaxed);
  d.ensure_vsync_running();
  if (d.drawn_since_ns == 0 || now_ns - d.drawn_since_ns > 2'000'000'000ull) {
    d.drawn = 0;
    d.drawn_since_ns = now_ns;  // after a still screen
  }
  ++d.drawn;
  if (now_ns - d.drawn_since_ns < 1'000'000'000ull) return;
  const auto ms = static_cast<uint32_t>((now_ns - d.drawn_since_ns) / 1'000'000ull);
  {
    std::lock_guard<std::mutex> hold(d.lock);
    send_packet(d.app, kRate, d.drawn, ms, 0);
  }
  d.drawn = 0;
  d.drawn_since_ns = now_ns;
}

void DisplayOut::resize(uint32_t width, uint32_t height) {
  Impl& d = *impl_;
  if (!width || !height || (width == width_ && height == height_)) return;
  @autoreleasepool {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    d.layer.bounds = CGRectMake(0, 0, width, height);
    d.layer.drawableSize = CGSizeMake(width, height);
    [CATransaction commit];
    [CATransaction flush];
  }
  width_ = width;
  height_ = height;
  d.say("the display: %ux%u now", width, height);
  std::lock_guard<std::mutex> hold(d.lock);
  send_packet(d.app, kContext, d.context.contextId, width, height);
  send_packet(d.app, kLive, d.live, 0, 0);
}

void DisplayOut::set_live(bool live) {
  Impl& d = *impl_;
  std::lock_guard<std::mutex> hold(d.lock);
  if (d.live == live) return;
  d.live = live;
  send_packet(d.app, kLive, live, 0, 0);
}

// MTLHeapDescriptor's setPinnedGPUAddress: (v@:Q, the method reims-vgpu's Metal platform pins a
// context's heaps with) on a small shared placement heap, as that platform makes them.
int metal_pins_gpu_address(uint64_t address) {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    MTLHeapDescriptor* heap = [MTLHeapDescriptor new];
    SEL pin = NSSelectorFromString(@"setPinnedGPUAddress:");
    if (!device || ![heap respondsToSelector:pin]) return -1;
    heap.size = 0x20000;
    heap.type = MTLHeapTypePlacement;
    heap.storageMode = MTLStorageModeShared;
    ((void (*)(id, SEL, uint64_t))objc_msgSend)(heap, pin, address);
    return [device newHeapWithDescriptor:heap] != nil ? 1 : 0;
  }
}
