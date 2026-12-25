// SPDX-License-Identifier: GPL-3.0-or-later

// Host test of kernel/wifi.cpp: what wifid asks of its driver (the Apple80211 ioctls), and the
// kernel events it and configd get when iOS turns Wi-Fi off and on.
//   scripts/test-host.sh
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "../../kernel/commpage.h"
#include "../../kernel/darwin.h"
#include "../../kernel/path.h"
#include "../../kernel/shm.h"
#include "../../kernel/trap.h"
#include "../../kernel/vm.h"
#include "../../kernel/wifi.h"

namespace idroid {
uint32_t g_log_mask = 0;
void logf(const char*, ...) {}
[[noreturn]] void fatal(const char* what, ...) { fprintf(stderr, "%s\n", what); abort(); }
int create_host_thread(pthread_t* t, const pthread_attr_t* a, void* (*fn)(void*), void* arg, bool) {
  return pthread_create(t, a, fn, arg);
}
namespace identity { bool watch() { return false; } }
namespace commpage { uint64_t absolute_time() { return 72 * kFrequency; } }
namespace path { const char* root() { return "/tmp/wifitest-none"; } }
namespace trap {
constexpr uint64_t kBad = 0x10;  // an address that faults
bool copy_in(void* dst, uint64_t src, size_t n) {
  return src > kBad && memcpy(dst, reinterpret_cast<void*>(src), n);
}
bool copy_out(uint64_t dst, const void* src, size_t n) {
  return dst > kBad && memcpy(reinterpret_cast<void*>(dst), src, n);
}
bool net_en0_ipv4(uint32_t* addr, uint32_t* mask) {
  *addr = wifi::offline() ? 0 : inet_addr("192.168.127.2");
  *mask = wifi::offline() ? 0 : inet_addr("255.255.255.0");
  return *addr != 0;
}
}  // namespace trap
}  // namespace idroid

using namespace idroid;

static int failed = 0;
#define CHECK(c) do { if (!(c)) { printf("wifitest:%d: %s\n", __LINE__, #c); ++failed; } } while (0)

struct Request { char name[16]; int32_t type, val; uint32_t len; uint64_t data; };
static_assert(sizeof(Request) == 40);

static int ask(uint32_t cmd, Request* r) {
  trap::Sys out = trap::Sys::ok();
  CHECK(wifi::handle_ioctl(3, cmd, reinterpret_cast<uint64_t>(r), &out));
  return out.err ;
}
static int get(int type, void* data = nullptr, uint32_t len = 0, int32_t* val = nullptr, uint32_t* got = nullptr) {
  Request r{"en0", type, 0, len, reinterpret_cast<uint64_t>(data)};
  const int e = ask(0xc02869c9u, &r);
  if (val) *val = r.val;
  if (got) *got = r.len;
  return e;
}
static int set(int type, const void* data = nullptr, uint32_t len = 0) {
  Request r{"en0", type, 0, len, reinterpret_cast<uint64_t>(data)};
  return ask(0x802869c8u, &r);
}
static int power(uint32_t on) {
  const uint32_t ask[3] = {1, 1, on};
  return set(19, ask, sizeof ask);
}

struct Event { uint32_t kev_class, subclass, code; std::vector<uint8_t> data; };
static bool next(int fd, Event* e, int ms = 3000) {
  uint8_t b[1024];
  pollfd p{fd, POLLIN, 0};
  if (poll(&p, 1, ms) != 1) return false;
  const ssize_t n = recv(fd, b, sizeof b, 0);
  uint32_t h[6];
  if (n < static_cast<ssize_t>(sizeof h)) return false;
  memcpy(h, b, sizeof h);
  CHECK(h[0] == static_cast<uint32_t>(n) && h[1] == 1);
  *e = {h[2], h[3], h[5], {b + sizeof h, b + n}};
  return true;
}

int main() {
  vm::g_guest_hi = ~0ull;  // (this test's own memory is the guest's)
  trap::Sys out = trap::Sys::ok();
  Request r{"en0", 13, 0, 0, 0};
  CHECK(!wifi::handle_ioctl(3, 0xc02869c9u, reinterpret_cast<uint64_t>(&r), &out));  // without --wifi
  CHECK(!wifi::offline());
  shm::init();
  wifi::init();

  // On, and on its network.
  int32_t val = 0;
  uint32_t len = 0;
  char ssid[33] = {};
  CHECK(!get(13, nullptr, 0, &val) && val == 4);
  CHECK(!get(1, ssid, 32, nullptr, &len) && len == 9 && !strcmp(ssid, "Carryseed"));
  CHECK(get(1, reinterpret_cast<void*>(trap::kBad), 32) == darwin::EFAULT_);
  uint8_t small[10016 + 8];
  memset(small, 0xee, sizeof small);
  CHECK(!get(254, small, 100) && small[100] == 0xee);  // no more than there is room for
  CHECK(!get(207, small, 10016) && small[10016] == 0xee);
  CHECK(get(207, small, 100) == darwin::EINVAL_);
  Request other{"en1", 13, 0, 0, 0};
  CHECK(ask(0xc02869c9u, &other) == darwin::ENXIO_);

  // A scan finds the network, once; one of other channels does not.
  uint8_t found[2280];  // (on the stack: a static program's heap is below what a guest has)
  CHECK(!set(10) && !get(11, found, sizeof found) && !memcmp(&found[0x61], "Carryseed", 9));
  uint64_t seen;  // when: with none, or one long ago, wifid does not join by itself
  memcpy(&seen, &found[0x8d0], 8);
  CHECK(seen == 72'000'000'000);
  CHECK(get(11, found, sizeof found) == darwin::EIO_);
  uint8_t scan[0x48 + 12] = {};
  const uint32_t one = 1, channel[3] = {1, 11, 0};
  memcpy(&scan[0x44], &one, 4), memcpy(&scan[0x48], channel, 12);
  CHECK(!set(10, scan, sizeof scan) && get(11, found, sizeof found) == darwin::EIO_);

  // The listener of 802.11 hears at once how the link is; configd's gets no such event.
  const int wifid = wifi::open_kev_socket(), configd = wifi::open_kev_socket();
  const uint32_t of80211[3] = {1, 6, 1}, network[3] = {1, 1, 0};
  Event e;
  CHECK(wifi::set_kev_filter(wifid, trap::kBad, &out) && out.err == darwin::EFAULT_);
  CHECK(wifi::set_kev_filter(wifid, reinterpret_cast<uint64_t>(of80211), &out) && !out.err);
  CHECK(wifi::set_kev_filter(configd, reinterpret_cast<uint64_t>(network), &out) && !out.err);
  CHECK(next(wifid, &e) && e.code == 4 && !strcmp(reinterpret_cast<char*>(e.data.data()), "en0"));
  CHECK(!next(configd, &e, 50));

  // Off: no network, and both are told.
  CHECK(!power(0) && wifi::offline() && !get(13, nullptr, 0, &val) && val == 0);
  CHECK(get(1, ssid, 32) == darwin::ENXIO_ && set(20) == darwin::ENXIO_);
  for (uint32_t want : {1, 4, 2, 3}) CHECK(next(wifid, &e) && e.kev_class == 6 && e.code == want);
  CHECK(next(configd, &e) && e.subclass == 2 && e.code == 12);
  CHECK(next(configd, &e) && e.subclass == 1 && e.code == 3 && e.data.size() == 52);
  CHECK(!power(0) && !next(wifid, &e, 50));  // off already

  // On: it joins by itself, the link first, and the change is told again after a second.
  CHECK(!power(1) && !wifi::offline());
  for (uint32_t want : {1, 4, 2, 3, 9}) {
    CHECK(next(wifid, &e) && e.code == want);
    int32_t rssi = 0;
    if (want != 4) continue;
    memcpy(&rssi, &e.data[16 + 4], 4);
    CHECK(!e.data[16] && rssi == -45);
  }
  CHECK(next(configd, &e) && e.code == 13);
  CHECK(next(configd, &e) && e.code == 1);
  CHECK(!next(wifid, &e, 500) && next(wifid, &e, 1500) && e.code == 2);
  CHECK(!next(wifid, &e, 1300));

  // Closed, it has no more events.
  wifi::on_fd_closed(wifid);
  CHECK(!set(22) && wifi::offline());
  CHECK(next(configd, &e) && e.code == 12);
  // Left, the network is still in reach, for wifid to join again; with Wi-Fi off it is not.
  CHECK(!set(10) && !get(11, found, sizeof found) && !set(20) && !wifi::offline());
  CHECK(!power(0) && (set(10) || get(11, found, sizeof found)));
  char left;
  CHECK(recv(wifid, &left, 1, 0) <= 0);
  if (!failed) printf("wifitest: ok\n");
  return failed != 0;
}
