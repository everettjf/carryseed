// SPDX-License-Identifier: GPL-3.0-or-later

// The Mac's display out (display_out.hpp): a CAMetalLayer in a Core Animation context of this
// process's, which the library draws the guest's presents into (rvg_macos_set_metal_layer) and
// the Mac app shows in its window by the context's ID (a CALayerHost). CAContext is QuartzCore's
// private class for a layer tree another process shows; its interface here is only what is used.
//
// The link is a Unix stream socket this process listens on, one app at a time, 16-byte packets:
//   to the app:   'IDCX' context ID, width, height   (at connect, and when the size changes)
//                 Each size has a context of its own, told once a picture of that size is in
//                 it; the one before keeps its last picture. So the app changes from one to the
//                 other in a step of its own (an iPhone Duo's screens stand differently: a
//                 shared layer showed one's picture turned as the other's for a frame or two).
//                 'IDLV' live (1: the layer shows the guest's picture; 0: the app shows its own)
//                 'IDFR' pictures drawn, in so many milliseconds (about once a second, while they come)
//   from the app: 'IDSH' showing (1: its window is on screen)
// A packet the app cannot take at once ends the link (send_packet): the app makes it again.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <errno.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <mutex>
#include <thread>
#include <vector>

#include "display_out.hpp"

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

// A packet whole, or the link's end: the presents that send them never wait for the app, and a
// part of a packet would leave the app's reads out of step.
bool send_packet(int fd, uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
  const uint32_t words[4] = {a, b, c, d};
  if (fd < 0) return false;
  if (send(fd, words, sizeof words, MSG_DONTWAIT) == static_cast<ssize_t>(sizeof words)) return true;
  shutdown(fd, SHUT_RDWR);
  return false;
}
}  // namespace

// A layer the app can show: one a panel size (an iPhone Duo has two), its context with it.
struct Shown {
  CAContext* context = nil;
  CAMetalLayer* layer = nil;
  uint32_t width = 0, height = 0;
};

struct DisplayOut::Impl {
  void (*say)(const char* fmt, ...) = nullptr;
  // The layer the library draws into, in no context: the drawables it asks of it are the latest
  // shown layer's (the guards below).
  CAMetalLayer* layer = nil;
  Shown shown;         // lock held: the one the app is told of
  bool untold = false;  // lock held: `shown` is another since the app was last told
  int listener = -1;
  std::mutex lock;
  int app = -1;  // lock held
  std::atomic<bool> showing{false};
  bool live = false;  // lock held
  CFTimeInterval live_said = 0;  // lock held: when a change of `live` was last logged
  uint32_t live_unsaid = 0;      // lock held: the changes since that were not
  uint32_t drawn = 0;  // pictures since `drawn_since` (the present lock's, gpu-host.cpp)
  CFTimeInterval drawn_since = 0;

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
        send_packet(fd, kContext, shown.context.contextId, shown.width, shown.height);
        send_packet(fd, kLive, live, 0, 0);
        untold = false;
        say("the display: the app connected (context %u)", shown.context.contextId);
      }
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
          if (showing.exchange(now) != now) say("the display: the app %s", now ? "shows it" : "hides it");
        }
      }
      std::lock_guard<std::mutex> hold(lock);
      if (app == fd) {
        app = -1;
        showing.store(false);
        say("the display: the app is gone");
      }
      close(fd);
    }
  }
};

namespace {

// reims-vgpu's Metal presenter sets its CAMetalLayer up and sizes it from worker threads with no
// CFRunLoop (rvg_macos_set_metal_layer on the hello thread and MetalPresenter::draw on
// reims-vgpu.window, calling setDrawableSize: on every frame). An implicit CATransaction left
// uncommitted on a thread without a run loop emits QuartzCore warnings and can stall a layer's
// drawables across processes. So the layer it is given (the face) is in no layer tree: it has the
// first panel's size, which the library lays the picture out by, its other settings are the
// shown layers' already (make_shown), and its drawables are those of the latest shown layer,
// of that one's size (the presenter fits the picture to the drawable it gets).
//
// Only CAMetalLayer's own methods are replaced, and only those the presenter calls or that
// belong to the drawables. Each original is stored before its replacement can be called, and
// read atomically.
std::atomic<const void*> g_face{nullptr};
std::atomic<void (*)(const char*, ...)> g_display_say{nullptr};
std::atomic<uint64_t> g_next_drawable_nils{0};
std::atomic<uint64_t> g_next_drawable_said_ns{0};  // when a nil was last logged
std::mutex g_shown_lock;
std::vector<Shown> g_shown;       // g_shown_lock held: the latest last, two at most

using SetSizeFn = void (*)(id, SEL, CGSize);
using SetObjFn = void (*)(id, SEL, id);
using SetFmtFn = void (*)(id, SEL, MTLPixelFormat);
using SetBoolFn = void (*)(id, SEL, BOOL);
using SetCSFn = void (*)(id, SEL, CGColorSpaceRef);
using NextDrawableFn = id (*)(id, SEL);

std::atomic<SetSizeFn> g_orig_set_drawable_size{nullptr};
std::atomic<SetObjFn> g_orig_set_device{nullptr};
std::atomic<SetFmtFn> g_orig_set_pixel_format{nullptr};
std::atomic<SetBoolFn> g_orig_set_fb_only{nullptr};
std::atomic<SetCSFn> g_orig_set_colorspace{nullptr};
std::atomic<NextDrawableFn> g_orig_next_drawable{nullptr};

inline bool is_face(id self) { return (__bridge const void*)self == g_face.load(std::memory_order_acquire); }

void face_set_drawable_size(id self, SEL _cmd, CGSize size) {
  if (!is_face(self)) g_orig_set_drawable_size.load()(self, _cmd, size);
}

void face_set_device(id self, SEL _cmd, id device) {
  if (!is_face(self)) g_orig_set_device.load()(self, _cmd, device);
}

void face_set_pixel_format(id self, SEL _cmd, MTLPixelFormat fmt) {
  if (!is_face(self)) g_orig_set_pixel_format.load()(self, _cmd, fmt);
}

void face_set_fb_only(id self, SEL _cmd, BOOL fb_only) {
  if (!is_face(self)) g_orig_set_fb_only.load()(self, _cmd, fb_only);
}

void face_set_colorspace(id self, SEL _cmd, CGColorSpaceRef cs) {
  if (!is_face(self)) g_orig_set_colorspace.load()(self, _cmd, cs);
}

id face_next_drawable(id self, SEL _cmd) {
  if (!is_face(self)) return g_orig_next_drawable.load()(self, _cmd);
  CAMetalLayer* layer = nil;
  {
    std::lock_guard<std::mutex> hold(g_shown_lock);
    if (g_shown.empty()) return nil;
    layer = g_shown.back().layer;
  }
  id drawable = g_orig_next_drawable.load()(layer, _cmd);
  if (!drawable) {
    // The first few, then one line in five seconds at most: a stalled presenter asks again
    // and again.
    const uint64_t n = ++g_next_drawable_nils;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    uint64_t said = g_next_drawable_said_ns.load();
    if ((n <= 5 || now - said >= 5000000000ull) && g_next_drawable_said_ns.compare_exchange_strong(said, now)) {
      if (auto say = g_display_say.load(std::memory_order_acquire))
        say("the display: nextDrawable returned nil (%llu so far, %.0fx%.0f, sync=%d)", (unsigned long long)n,
            layer.drawableSize.width, layer.drawableSize.height, (int)layer.displaySyncEnabled);
    }
  }
  return drawable;
}

// Replaces CAMetalLayer's own `sel` with `mine`, the original into `orig` first. A method the
// class only inherits is left alone: replacing it would replace its superclass's.
template <typename Fn>
void guard_method(Class cls, SEL sel, std::atomic<Fn>& orig, Fn mine) {
  Method m = class_getInstanceMethod(cls, sel);
  if (!m || m == class_getInstanceMethod(class_getSuperclass(cls), sel)) return;
  orig.store(reinterpret_cast<Fn>(method_getImplementation(m)));
  orig.store(reinterpret_cast<Fn>(method_setImplementation(m, reinterpret_cast<IMP>(mine))));
}

void install_metal_layer_guards(CAMetalLayer* face, void (*say)(const char* fmt, ...)) {
  g_display_say.store(say, std::memory_order_release);
  g_face.store((__bridge const void*)face, std::memory_order_release);
  static std::once_flag once;
  std::call_once(once, [] {
    Class cls = [CAMetalLayer class];
    guard_method(cls, @selector(setDrawableSize:), g_orig_set_drawable_size, &face_set_drawable_size);
    guard_method(cls, @selector(setDevice:), g_orig_set_device, &face_set_device);
    guard_method(cls, @selector(setPixelFormat:), g_orig_set_pixel_format, &face_set_pixel_format);
    guard_method(cls, @selector(setFramebufferOnly:), g_orig_set_fb_only, &face_set_fb_only);
    guard_method(cls, @selector(setColorspace:), g_orig_set_colorspace, &face_set_colorspace);
    guard_method(cls, @selector(nextDrawable), g_orig_next_drawable, &face_next_drawable);
  });
}

// The first panel's size, on the face: the library lays its picture out by it.
void size_face(CAMetalLayer* face, uint32_t width, uint32_t height) {
  @autoreleasepool {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    face.bounds = CGRectMake(0, 0, width, height);
    const CGSize size = CGSizeMake(width, height);
    if (auto original = g_orig_set_drawable_size.load())
      original(face, @selector(setDrawableSize:), size);
    else
      face.drawableSize = size;
    [CATransaction commit];
    [CATransaction flush];
  }
}

// The shown layer of a size, the latest from now on: the one there is, or a new one in a context
// of its own. One of a third size takes the place of the older of two.
Shown make_shown(uint32_t width, uint32_t height) {
  std::lock_guard<std::mutex> hold(g_shown_lock);
  for (size_t i = 0; i < g_shown.size(); ++i) {
    if (g_shown[i].width != width || g_shown[i].height != height) continue;
    std::rotate(g_shown.begin() + static_cast<ptrdiff_t>(i), g_shown.begin() + static_cast<ptrdiff_t>(i) + 1,
                g_shown.end());
    return g_shown.back();
  }
  Shown s;
  s.width = width, s.height = height;
  @autoreleasepool {
    s.context = [CAContext contextWithCGSConnection:CGSMainConnectionID() options:@{}];
    if (!s.context) return s;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    s.layer = [CAMetalLayer layer];
    s.layer.anchorPoint = CGPointZero;
    s.layer.bounds = CGRectMake(0, 0, width, height);
    s.layer.contentsScale = 1;
    s.layer.drawableSize = CGSizeMake(width, height);
    s.layer.device = MTLCreateSystemDefaultDevice();
    s.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    // No color space is set, as before: with one, every Mac would show iOS's colors differently.
    s.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    s.layer.opaque = YES;
    s.layer.framebufferOnly = NO;
    // displaySyncEnabled stays the layer's default (on), as before: off changes every Mac's frame pacing.
    s.context.layer = s.layer;
    [CATransaction commit];
    [CATransaction flush];
  }
  if (g_shown.size() == 2) g_shown.erase(g_shown.begin());
  g_shown.push_back(s);
  return s;
}

}  // namespace

DisplayOut::DisplayOut(void (*say)(const char* fmt, ...)) : impl_(new Impl) { impl_->say = say; }

DisplayOut::~DisplayOut() = default;

bool DisplayOut::start(uint32_t width, uint32_t height, const std::string& socket_path) {
  Impl& d = *impl_;
  @autoreleasepool {
    d.shown = make_shown(width, height);
    if (!d.shown.context) {
      d.say("the display: no Core Animation context");
      return false;
    }
    d.layer = [CAMetalLayer layer];
    size_face(d.layer, width, height);
    install_metal_layer_guards(d.layer, d.say);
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
  d.say("the display: context %u, %ux%u, app link %s", d.shown.context.contextId, width, height, addr.sun_path);
  return true;
}

void* DisplayOut::window() const { return (__bridge void*)impl_->layer; }

bool DisplayOut::showing() { return impl_->showing.load(); }

// Live is told by the copy notice (set_live); this counts the pictures, for the app's status.
void DisplayOut::note_presented() {
  Impl& d = *impl_;
  const CFTimeInterval now = CACurrentMediaTime();
  if (now - d.drawn_since > 2) d.drawn = 0, d.drawn_since = now;  // after a still screen
  ++d.drawn;
  if (now - d.drawn_since < 1) return;
  const auto ms = static_cast<uint32_t>((now - d.drawn_since) * 1000);
  {
    std::lock_guard<std::mutex> hold(d.lock);
    send_packet(d.app, kRate, d.drawn, ms, 0);
  }
  d.drawn = 0, d.drawn_since = now;
}

void DisplayOut::resize(uint32_t width, uint32_t height) {
  Impl& d = *impl_;
  if (!width || !height || (width == width_ && height == height_)) return;
  const Shown next = make_shown(width, height);
  if (!next.context) return;
  width_ = width;
  height_ = height;
  d.say("the display: %ux%u now", width, height);
  std::lock_guard<std::mutex> hold(d.lock);
  d.shown = next;
  d.untold = true;
}

void DisplayOut::tell() {
  Impl& d = *impl_;
  std::lock_guard<std::mutex> hold(d.lock);
  if (!d.untold) return;
  d.untold = false;
  send_packet(d.app, kContext, d.shown.context.contextId, d.shown.width, d.shown.height);
  send_packet(d.app, kLive, d.live, 0, 0);
}

void DisplayOut::set_live(bool live) {
  Impl& d = *impl_;
  std::lock_guard<std::mutex> hold(d.lock);
  if (d.live == live) return;
  d.live = live;
  send_packet(d.app, kLive, live, 0, 0);
  // A line a second at most, with the count of the changes that got none.
  const CFTimeInterval now = CACurrentMediaTime();
  if (now - d.live_said < 1) {
    ++d.live_unsaid;
    return;
  }
  if (d.live_unsaid)
    d.say("the display: %s (%u changes before it not logged)", live ? "live" : "fallback", d.live_unsaid);
  else
    d.say("the display: %s", live ? "live" : "fallback");
  d.live_said = now;
  d.live_unsaid = 0;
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
