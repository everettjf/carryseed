// SPDX-License-Identifier: GPL-3.0-or-later

// The Wi-Fi of en0 as iOS sees it (wifi.h): answers the Apple80211 requests of wifid and others
// (SIOCGA80211, SIOCSA80211) and delivers the kernel events they wait for (PF_SYSTEM:
// KEV_IEEE80211_CLASS, KEV_NETWORK_CLASS).
//
// From iDroid (kernel/wifi.cpp, https://github.com/iDroid; GPL-3.0-or-later), where the state is the
// Android phone's Wi-Fi. Here there is one network, which is always in reach: the Mac's.
//
// Darwin ABI struct layouts and ioctl numbers follow XNU headers (sys/sockio.h,
// net/if.h, sys/kern_event.h) and observed iOS 27.2.1 (24B156) wifid/configd calls.
#include "wifi.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <vector>

#include "commpage.h"
#include "darwin.h"
#include "identity.h"
#include "log.h"
#include "path.h"
#include "shm.h"
#include "signals.h"
#include "vm.h"

namespace idroid::wifi {
namespace {

namespace d = idroid::darwin;

constexpr char kSsid[] = "Carryseed";
using trap::Sys;

// ---- Darwin kernel event constants (sys/kern_event.h, net/if_var.h, netinet/in_var.h) ----

constexpr uint32_t kKevVendorApple = 1;
constexpr uint32_t kKevClassNetwork = 1;
constexpr uint32_t kKevClassIeee80211 = 6;
constexpr uint32_t kKevSubclassInet = 1;
constexpr uint32_t kKevSubclassDl = 2;
constexpr uint32_t kKevSubclass80211 = 1;

constexpr uint32_t kKevInetNewAddr = 1;
constexpr uint32_t kKevInetAddrDeleted = 3;

constexpr uint32_t kKevDlLinkOff = 12;
constexpr uint32_t kKevDlLinkOn = 13;

// Apple80211 event codes (KEV_IEEE80211_CLASS, subclass 1).
constexpr uint32_t kEvtPowerChanged = 1;
constexpr uint32_t kEvtSsidChanged = 2;
constexpr uint32_t kEvtBssidChanged = 3;
constexpr uint32_t kEvtLinkChanged = 4;
constexpr uint32_t kEvtAssocDone = 9;
constexpr uint32_t kEvtScanDone = 10;

// Apple80211 channel flags.
constexpr uint32_t kChanFlag20MHz = 0x0002;
constexpr uint32_t kChanFlag2GHz = 0x0008;
constexpr uint32_t kChanFlag5GHz = 0x0010;
constexpr uint32_t kChanFlagActive = 0x0080;
constexpr uint32_t kChanFlag80MHz = 0x0400;

struct KevHeader {
  uint32_t total_size;
  uint32_t vendor_code;
  uint32_t kev_class;
  uint32_t kev_subclass;
  uint32_t id;
  uint32_t event_code;
};
static_assert(sizeof(KevHeader) == 24);

// KEV_NETWORK_CLASS carries interface name ("en") and unit (0) separately; configd joins them.
struct NetEventData {
  uint32_t if_family;
  uint32_t if_unit;
  char if_name[16];
};
static_assert(sizeof(NetEventData) == 24);

// KEV_INET_SUBCLASS (struct kev_in_data): net..subnetmask in host order, addr/broadcast in network order.
struct InetEventData {
  uint32_t if_family;
  uint32_t if_unit;
  char if_name[16];
  uint32_t addr;
  uint32_t net;
  uint32_t netmask;
  uint32_t subnet;
  uint32_t subnetmask;
  uint32_t broadcast;
  uint32_t dst;
};
static_assert(sizeof(InetEventData) == 52);

struct LinkChangedData {
  uint8_t down;
  uint8_t pad0[3];
  int32_t rssi;
  uint16_t snr;
  uint16_t noise;
  uint8_t pad1[4];
  uint8_t involuntary;
  uint8_t pad2[3];
  uint32_t reason;
  uint32_t subreason;
  uint8_t pad3[4];
};
static_assert(sizeof(LinkChangedData) == 32);

struct A80211Req {
  char if_name[16];
  int32_t req_type;
  int32_t req_val;
  uint32_t req_len;
  uint64_t req_data;
};
static_assert(sizeof(A80211Req) == 40);

struct A80211Channel {
  uint32_t version;
  uint32_t channel;
  uint32_t flags;
};
static_assert(sizeof(A80211Channel) == 12);

// Shared arena state across all guest processes.
// Sized to hold 16-byte interface name + 0x21c-byte ASSOC_DONE payload (556 bytes).
constexpr size_t kMaxEventData = 600;
constexpr size_t kEventRingSize = 32;
constexpr size_t kMaxScanChannels = 64;

struct SharedEvent {
  uint32_t seq;
  uint32_t kev_class;
  uint32_t kev_subclass;
  uint32_t event_code;
  uint32_t data_len;
  uint8_t data[kMaxEventData];
};

struct Shared {
  shm::Lock lock;
  std::atomic<uint32_t> event_seq{0};
  std::atomic<bool> powered{true};
  std::atomic<bool> associated{true};
  uint32_t scan_index = 0;
  uint32_t scan_channel_count = 0;
  uint32_t scan_channels[kMaxScanChannels]{};
  SharedEvent events[kEventRingSize]{};
};

Shared* g_shared = nullptr;

// The network, and what a phone near its access point would measure.
struct Network {
  bool powered, associated;
  int32_t rssi = -45;         // dBm
  uint32_t frequency = 5180;  // MHz
  uint32_t link_speed = 866;  // Mbps
  uint32_t ssid_len = sizeof kSsid - 1;
  uint8_t bssid[6] = {0x02, 0xd2, 0x7a, 0x00, 0x00, 0x02};
};
constexpr int32_t kNoise = -95;

Network current() {
  Network n{};
  n.powered = powered();
  n.associated = associated();
  return n;
}

// Per-process PF_SYSTEM SYSPROTO_EVENT sockets.
struct KevSocket {
  int guest_fd;
  int write_fd;
  uint32_t vendor;
  uint32_t kev_class;
  uint32_t kev_subclass;
  bool filtered;
};

std::mutex g_kev_lock;
std::vector<KevSocket> g_kev_sockets;
bool g_kev_watching = false;
std::atomic<uint32_t> g_kev_id_counter{1};

uint32_t freq_to_channel(uint32_t freq) {
  if (freq == 2484) return 14;
  if (freq >= 2412 && freq <= 2472) return (freq - 2407) / 5;
  if (freq >= 5180 && freq <= 5885) return (freq - 5000) / 5;
  if (freq >= 5955 && freq <= 7115) return (freq - 5950) / 5;
  return 36;
}

A80211Channel make_channel(uint32_t freq) {
  A80211Channel ch{};
  ch.version = 1;
  ch.channel = freq_to_channel(freq);
  if (freq >= 2400 && freq < 3000)
    ch.flags = kChanFlag2GHz | kChanFlag20MHz | kChanFlagActive;
  else
    ch.flags = kChanFlag5GHz | kChanFlag80MHz | kChanFlagActive;
  return ch;
}

bool give_guest(const A80211Req& req, const void* src, size_t n) {
  if (!req.req_data || req.req_len == 0) return true;
  if (!vm::range_in_guest(req.req_data, req.req_len)) return false;
  // (No answer is longer than this; what is beyond it in a longer buffer stays as it is.)
  std::vector<uint8_t> all(std::min<size_t>(req.req_len, 16 * 1024));
  memcpy(all.data(), src, std::min(all.size(), n));
  return trap::copy_out(req.req_data, all.data(), all.size());
}

// The request itself again, with its value or length filled in.
Sys give_request(uint64_t arg, const A80211Req& req) {
  return trap::copy_out(arg, &req, sizeof req) ? Sys::ok() : Sys::fail(d::EFAULT_);
}

void push_shared_event_locked(uint32_t kev_class, uint32_t kev_subclass, uint32_t code,
                              const void* payload, uint32_t payload_len) {
  uint32_t seq = g_shared->event_seq.load(std::memory_order_relaxed) + 1;
  SharedEvent& slot = g_shared->events[seq % kEventRingSize];
  slot.seq = seq;
  slot.kev_class = kev_class;
  slot.kev_subclass = kev_subclass;
  slot.event_code = code;
  slot.data_len = std::min<uint32_t>(payload_len, sizeof slot.data);
  if (slot.data_len && payload) memcpy(slot.data, payload, slot.data_len);
  g_shared->event_seq.store(seq, std::memory_order_release);
}

void push_80211_event_locked(uint32_t code, const void* extra = nullptr, uint32_t extra_len = 0) {
  uint8_t buf[kMaxEventData] = {};
  memcpy(buf, "en0", 4);
  uint32_t n = 16;
  if (extra && extra_len) {
    uint32_t copy = std::min<uint32_t>(extra_len, sizeof(buf) - n);
    memcpy(buf + n, extra, copy);
    n += copy;
  }
  push_shared_event_locked(kKevClassIeee80211, kKevSubclass80211, code, buf, n);
}

// ASSOC_DONE (event 9): 0x21c-byte payload after 16-byte "en0" name; result at 0x214, given flag at 0x218.
void push_assoc_done_locked(int32_t result) {
  uint8_t b[0x21c] = {};
  const uint32_t given = 1;
  memcpy(b + 0x214, &result, 4);
  memcpy(b + 0x218, &given, 4);
  push_80211_event_locked(kEvtAssocDone, b, sizeof b);
}

void push_dl_event_locked(uint32_t code) {
  NetEventData d{};
  d.if_family = 2;  // IFNET_FAMILY_ETHERNET
  d.if_unit = 0;
  memcpy(d.if_name, "en", 3);
  push_shared_event_locked(kKevClassNetwork, kKevSubclassDl, code, &d, sizeof d);
}

void push_inet_event_locked(uint32_t code, uint32_t addr, uint32_t mask) {
  if (!addr) return;
  const uint32_t m = mask ? mask : htonl(0xffffff00u);
  const uint32_t a_h = ntohl(addr);
  const uint32_t m_h = ntohl(m);
  InetEventData d{};
  d.if_family = 2;
  d.if_unit = 0;
  memcpy(d.if_name, "en", 3);
  d.addr = addr;
  d.net = a_h & m_h;
  d.netmask = m_h;
  d.subnet = a_h & m_h;
  d.subnetmask = m_h;
  d.broadcast = addr | ~m;
  d.dst = 0;
  push_shared_event_locked(kKevClassNetwork, kKevSubclassInet, code, &d, sizeof d);
}

void deliver_event_to_local_sockets(const SharedEvent& ev) {
  uint8_t pkt[sizeof(KevHeader) + sizeof(ev.data)] = {};
  KevHeader hdr{};
  hdr.total_size = sizeof(KevHeader) + ev.data_len;
  hdr.vendor_code = kKevVendorApple;
  hdr.kev_class = ev.kev_class;
  hdr.kev_subclass = ev.kev_subclass;
  hdr.id = g_kev_id_counter++;
  hdr.event_code = ev.event_code;
  memcpy(pkt, &hdr, sizeof hdr);
  if (ev.data_len) memcpy(pkt + sizeof hdr, ev.data, ev.data_len);

  std::lock_guard<std::mutex> hold(g_kev_lock);
  for (const auto& s : g_kev_sockets) {
    if (!s.filtered) continue;
    if (s.vendor != 0 && s.vendor != hdr.vendor_code) continue;
    if (s.kev_class != 0 && s.kev_class != hdr.kev_class) continue;
    if (s.kev_subclass != 0 && s.kev_subclass != hdr.kev_subclass) continue;
    send(s.write_fd, pkt, hdr.total_size, MSG_DONTWAIT | MSG_NOSIGNAL);
  }
}

// Hands the events on. SpringBoard asks wifid for the strength of the signal when the network
// changes, now and then before wifid has looked at the link, and waits then for a driver's regular
// reports, which there are none of here: the change is told once more a second later.
void* kev_watch_main(void* arg) {
  uint32_t seen = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(arg));
  bool joined = false;
  while (true) {
    if (!shm::wait(&g_shared->event_seq, seen, joined ? 1000000000 : -1) && joined) {
      joined = false;
      if (!associated()) continue;
      SharedEvent ev{};
      ev.kev_class = kKevClassIeee80211;
      ev.kev_subclass = kKevSubclass80211;
      ev.event_code = kEvtSsidChanged;
      memcpy(ev.data, "en0", 4);
      ev.data_len = 16;
      deliver_event_to_local_sockets(ev);
      continue;
    }
    uint32_t now = g_shared->event_seq.load(std::memory_order_acquire);
    if (now == seen) continue;
    if (now - seen > kEventRingSize) seen = now - kEventRingSize;
    while (seen != now) {
      ++seen;
      SharedEvent copy{};
      {
        shm::Hold hold(g_shared->lock);
        copy = g_shared->events[seen % kEventRingSize];
      }
      if (copy.seq != seen) continue;
      deliver_event_to_local_sockets(copy);
      joined |= copy.kev_class == kKevClassIeee80211 && copy.event_code == kEvtAssocDone;
    }
  }
}

void ensure_kev_watcher_locked() {
  if (g_kev_watching || !g_shared) return;
  pthread_t t;
  uint32_t start = g_shared->event_seq.load(std::memory_order_acquire);
  if (create_host_thread(&t, nullptr, kev_watch_main,
                         reinterpret_cast<void*>(static_cast<uintptr_t>(start))) == 0) {
    pthread_detach(t);
    g_kev_watching = true;
  }
}

LinkChangedData link_data(bool up) {
  LinkChangedData lc{};
  lc.down = up ? 0 : 1;
  lc.rssi = Network{}.rssi;
  lc.noise = static_cast<uint16_t>(static_cast<int16_t>(kNoise));
  lc.snr = static_cast<uint16_t>(lc.rssi - kNoise);
  return lc;
}

// Builds minimal IEEE 802.11 Information Elements (SSID + Supported Rates + RSN).
size_t build_ies(const Network& r, uint8_t* dst, size_t cap) {
  size_t pos = 0;
  auto push_ie = [&](uint8_t id, const void* data, uint8_t len) {
    if (pos + 2 + len > cap) return;
    dst[pos++] = id;
    dst[pos++] = len;
    if (len) memcpy(dst + pos, data, len);
    pos += len;
  };
  uint8_t slen = static_cast<uint8_t>(std::min<uint32_t>(r.ssid_len, 32));
  push_ie(0, kSsid, slen);
  static constexpr uint8_t kRates[] = {0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24};
  push_ie(1, kRates, sizeof kRates);
  static constexpr uint8_t kExtRates[] = {0x30, 0x48, 0x60, 0x6c};
  push_ie(50, kExtRates, sizeof kExtRates);
  // RSN: CCMP, and OWE (encrypted, no password) as the way in, so that who forgot the network or
  // turned Auto-Join off can join it again with a tap. SAE would ask for a password, of which there
  // is none. Settings calls an OWE network unsecured, as it does an open one.
  static constexpr uint8_t kRsn[] = {
      0x01, 0x00,              // version 1
      0x00, 0x0f, 0xac, 0x04,  // group cipher: CCMP
      0x01, 0x00,              // pairwise count: 1
      0x00, 0x0f, 0xac, 0x04,  // pairwise cipher: CCMP
      0x01, 0x00,              // AKM count: 1
      0x00, 0x0f, 0xac, 0x12,  // AKM: OWE
      0xc0, 0x00,              // RSN capabilities: MFPC | MFPR
  };
  push_ie(48, kRsn, sizeof kRsn);
  return pos;
}

// Fills apple80211_scan_result (iOS 27.2.1 2280-byte layout: elements_length at +0x8a,
// elements data starting at +0x8c).
Sys fill_scan_result(const A80211Req& req, const Network& r) {
  if (!req.req_data || req.req_len < 0x90) return Sys::fail(d::EINVAL_);
  uint8_t buf[0x8e8] = {};
  uint16_t caller_ie_room = 0;
  if (!trap::copy_in(&caller_ie_room, req.req_data + 0x8a, 2)) return Sys::fail(d::EFAULT_);
  size_t max_ie = req.req_len > 0x8c ? std::min<size_t>(req.req_len - 0x8c, 1024) : 0;
  if (caller_ie_room > 0 && caller_ie_room < max_ie) max_ie = caller_ie_room;

  uint32_t ver = 1;
  A80211Channel ch = make_channel(r.frequency);
  uint16_t noise_known = 1;
  int16_t noise = -95;
  int16_t rssi = static_cast<int16_t>(std::clamp(r.rssi, -100, -20));
  int16_t snr = static_cast<int16_t>(std::max(0, rssi - noise));
  uint16_t beacon_iv = 100;
  const uint16_t cap = 0x0431;  // ESS | Privacy | ShortPreamble | ShortSlot
  uint8_t rate_count = 12;
  static constexpr uint32_t kRates[12] = {1, 2, 5, 11, 6, 9, 12, 18, 24, 36, 48, 54};
  uint8_t slen = static_cast<uint8_t>(std::min<uint32_t>(r.ssid_len, 32));

  memcpy(buf + 0x00, &ver, 4);
  memcpy(buf + 0x04, &ch, sizeof ch);
  memcpy(buf + 0x10, &noise_known, 2);
  memcpy(buf + 0x12, &noise, 2);
  memcpy(buf + 0x14, &snr, 2);
  memcpy(buf + 0x16, &rssi, 2);
  memcpy(buf + 0x18, &beacon_iv, 2);
  memcpy(buf + 0x1a, &cap, 2);
  memcpy(buf + 0x1c, r.bssid, 6);
  buf[0x22] = rate_count;
  memcpy(buf + 0x24, kRates, sizeof kRates);
  buf[0x60] = slen;
  if (slen) memcpy(buf + 0x61, kSsid, slen);
  // The age in milliseconds at 0x84 and the flags at 0x88 stay 0. When the network was seen is at
  // 0x8d0, after the room for the information elements, in nanoseconds of mach_absolute_time:
  // joining by itself, wifid leaves out what it takes to be older than ten seconds.
  const uint64_t seen_ns = commpage::absolute_time() / commpage::kTimebaseDenom * commpage::kTimebaseNumer;
  memcpy(buf + 0x8d0, &seen_ns, 8);
  size_t ie_len = max_ie ? build_ies(r, buf + 0x8c, max_ie) : 0;
  uint16_t ie_len16 = static_cast<uint16_t>(ie_len);
  memcpy(buf + 0x8a, &ie_len16, 2);

  return give_guest(req, buf, sizeof buf) ? Sys::ok() : Sys::fail(d::EFAULT_);
}

static constexpr uint16_t kSupportedFreqs[] = {
    2412, 2417, 2422, 2427, 2432, 2437, 2442, 2447, 2452, 2457, 2462, 2467, 2472,
    5180, 5200, 5220, 5240, 5260, 5280, 5300, 5320,
    5500, 5520, 5540, 5560, 5580, 5600, 5620, 5640, 5660, 5680, 5700,
    5745, 5765, 5785, 5805, 5825,
};
constexpr size_t kNumSupportedFreqs = sizeof(kSupportedFreqs) / sizeof(kSupportedFreqs[0]);

bool channel_matches_scan_locked(uint32_t ch) {
  if (g_shared->scan_channel_count == 0) return true;
  for (uint32_t i = 0; i < g_shared->scan_channel_count; ++i)
    if (g_shared->scan_channels[i] == ch) return true;
  return false;
}

Sys handle_get_a80211(uint64_t arg, A80211Req& req) {
  const Network r = current();
  bool assoc = (r.powered != 0 && r.associated != 0);

  switch (req.req_type) {
    case 12: {  // CARD_CAPABILITIES: raw bitmask bytes (no version prefix)
      uint8_t bits[32] = {};
      // AES(2), AES_CCM(3), PMGT(6), SHPREAMBLE(9), SHSLOT(10), WPA2(14), WME(17), SGI20(19), SGI40(20),
      // OWE(96): without it wifid asks a password of who joins.
      static constexpr uint8_t kCaps[] = {2, 3, 6, 9, 10, 14, 17, 19, 20, 96};
      for (uint8_t bit : kCaps) bits[bit / 8] |= static_cast<uint8_t>(1u << (bit % 8));
      if (!give_guest(req, bits, sizeof bits)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 19: {  // POWER
      struct { uint32_t version, num_radios, state[4]; } ans = {1, 1, {r.powered ? 1u : 0u, 0, 0, 0}};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 15:  // OP_MODE: station (APPLE80211_M_STA = 1)
      req.req_val = 1;
      return give_request(arg, req);
    case 5:   // POWERSAVE
    case 18:  // INT_MIT
    case 96:  // VIRTUAL_IF_ROLE (0 = primary infrastructure interface)
      req.req_val = 0;
      return give_request(arg, req);
    case 97: {  // VIRTUAL_IF_PARENT
      char parent[16] = "en0";
      if (!give_guest(req, parent, sizeof parent)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 7:  // TXPOWER (dBm)
      req.req_val = 20;
      return give_request(arg, req);
    case 8:  // RATE (Mbps)
      req.req_val = assoc ? static_cast<int32_t>(r.link_speed ? r.link_speed : 866) : 0;
      return give_request(arg, req);
    case 13: {  // STATE: 4=RUN, 0=INIT; also fill {version=1, state} when req_data is given
      int32_t st = assoc ? 4 : 0;
      req.req_val = st;
      if (req.req_data && req.req_len >= 8) {
        int32_t ans[2] = {1, st};
        if (!give_guest(req, ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      }
      return give_request(arg, req);
    }
    case 14: {  // PHY_MODE
      uint32_t active = r.frequency < 4000 ? 0x10u : 0x80u;  // 11n / 11ac
      struct { uint32_t version, supported, active; } ans = {1, 0x1ffu, assoc ? active : 0u};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 21:  // ASSOCIATE_RESULT: 0=in progress, 1=success, 2+=failure
      req.req_val = assoc ? 1 : 2;
      return give_request(arg, req);
    case 28:  // LOCALE (1 = FCC/US)
      req.req_val = 1;
      return give_request(arg, req);
    case 39:  // TX_NSS
      req.req_val = 2;
      return give_request(arg, req);
    case 43:  // DRIVER_VERSION
    case 44: {  // HARDWARE_VERSION
      char ver[256] = "Carryseed";
      if (!give_guest(req, ver, sizeof ver)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 50:   // COUNTRY_CODE
    case 51: { // COUNTRY_CODE (short form, 3 bytes)
      char cc[4] = "US";
      if (!give_guest(req, cc, 3)) return Sys::fail(d::EFAULT_);
      req.req_len = 2;
      return give_request(arg, req);
    }
    case 57:  // WOW_PARAMETERS / WoW state
      req.req_val = 0;
      return give_request(arg, req);
    case 106: {  // RSSI_BOUNDS: {version=1, min, max, threshold}
      int32_t ans[4] = {1, -100, -20, -80};
      if (!give_guest(req, ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 207: {  // CHANNELS_INFO (10016 bytes)
      constexpr size_t kInfoSize = 10016;
      if (req.req_len < kInfoSize) return Sys::fail(d::EINVAL_);
      std::vector<uint8_t> buf(kInfoSize, 0);
      uint16_t count = static_cast<uint16_t>(kNumSupportedFreqs);
      memcpy(buf.data() + 12, &count, 2);
      for (size_t i = 0; i < kNumSupportedFreqs; ++i) {
        A80211Channel ch = make_channel(kSupportedFreqs[i]);
        buf[0x32e + i] = static_cast<uint8_t>(ch.channel);
        memcpy(buf.data() + 0x12d0 + i * 4, &ch.flags, 4);
      }
      if (!give_guest(req, buf.data(), buf.size())) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 27:    // SUPPORTED_CHANNELS
    case 254: { // SUPPORTED_CHANNELS_EXT
      uint8_t buf[8 + kNumSupportedFreqs * sizeof(A80211Channel)] = {};
      uint32_t ver = 1;
      uint32_t count = static_cast<uint32_t>(kNumSupportedFreqs);
      memcpy(buf + 0, &ver, 4);
      memcpy(buf + 4, &count, 4);
      for (size_t i = 0; i < kNumSupportedFreqs; ++i) {
        A80211Channel ch = make_channel(kSupportedFreqs[i]);
        memcpy(buf + 8 + i * sizeof(A80211Channel), &ch, sizeof ch);
      }
      if (!give_guest(req, buf, sizeof buf)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 1: {  // SSID
      if (!assoc || r.ssid_len == 0) return Sys::fail(d::ENXIO_);
      uint32_t slen = std::min<uint32_t>(r.ssid_len, 32);
      if (!give_guest(req, kSsid, slen)) return Sys::fail(d::EFAULT_);
      req.req_len = slen;
      return give_request(arg, req);
    }
    case 2: {  // AUTH_TYPE: lower OPEN (1), upper WPA3-SAE (64)
      if (!assoc) return Sys::fail(d::ENXIO_);
      struct { uint32_t version, lower, upper, extended; } ans = {1, 1, 64, 0};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 4: {  // CHANNEL
      if (!assoc) return Sys::fail(d::ENXIO_);
      struct { uint32_t version; A80211Channel ch; } ans = {1, make_channel(r.frequency)};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 9: {  // BSSID
      if (!assoc) return Sys::fail(d::ENXIO_);
      if (!give_guest(req, r.bssid, 6)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 16: {  // RSSI (52 bytes on iOS 27; first 44 bytes match classic layout)
      if (!assoc) return Sys::fail(d::ENXIO_);
      int32_t v = std::clamp(r.rssi, -100, -20);
      struct {
        uint32_t version, num_radios, unit;
        int32_t rssi[4], aggregate, rssi_ext[4], aggregate_ext;
        int32_t extra[2];
      } ans = {1, 1, 0 /* APPLE80211_UNIT_DBM */, {v, 0, 0, 0}, v, {v, 0, 0, 0}, v, {0, 0}};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 17: {  // NOISE (52 bytes on iOS 27; first 44 bytes match classic layout)
      if (!assoc) return Sys::fail(d::ENXIO_);
      int32_t v = -95;
      struct {
        uint32_t version, num_radios, unit;
        int32_t noise[4], aggregate, noise_ext[4], aggregate_ext;
        int32_t extra[2];
      } ans = {1, 1, 0 /* APPLE80211_UNIT_DBM */, {v, 0, 0, 0}, v, {v, 0, 0, 0}, v, {0, 0}};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 11: {  // SCAN_RESULT: yield current network once if it matches requested channels, then EIO
      uint32_t idx = 0;
      bool matches = true;
      uint32_t cur_ch = freq_to_channel(r.frequency);
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        matches = channel_matches_scan_locked(cur_ch);
        idx = g_shared->scan_index++;
      }
      if (!r.powered || !matches || idx > 0) return Sys::fail(d::EIO_);  // (in reach, joined or not)
      return fill_scan_result(req, r);
    }
    case 103: {  // CURRENT_NETWORK
      if (!assoc) return Sys::fail(d::ENXIO_);
      return fill_scan_result(req, r);
    }
    case 80: {  // LINK_CHANGED_EVENT_DATA
      const LinkChangedData lc = link_data(assoc);
      if (!give_guest(req, &lc, sizeof lc)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    default:
      ILOG(kMissing, "SIOCGA80211 type=%d val=%d len=%u", req.req_type, req.req_val, req.req_len);
      return Sys::fail(d::EOPNOTSUPP_);
  }
}

// Every process with a network path to look at (NECP) watches this file (bsd_net.cpp,
// start_route_watch): one moved into place has them look now, not at their next check. It says
// nothing itself; net_if_info() then asks Linux.
void route_changed() {
  char file[path::kMax + 32], next[path::kMax + 48];
  snprintf(file, sizeof file, "%s/../network-v4", path::root());
  snprintf(next, sizeof next, "%s.%d", file, static_cast<int>(getpid()));
  const int fd = open(next, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0644);
  if (fd < 0) return;
  close(fd);
  if (rename(next, file) != 0) unlink(next);
}

// The radio on or off, on the network or not, as iOS asks; `tell`: the events also where nothing
// changes (an association that is asked for ends with its events). en0's address goes with the
// network (net_if_info), and configd hears so.
void change(bool power, bool join, bool tell = false) {
  if (!g_shared) return;
  uint32_t addr = 0, mask = 0;
  trap::net_en0_ipv4(&addr, &mask);  // as it is before, where there is one
  const bool was_powered = powered(), was_joined = associated();
  g_shared->powered.store(power, std::memory_order_release);
  g_shared->associated.store(power && join, std::memory_order_release);
  if (!addr) trap::net_en0_ipv4(&addr, &mask);
  const bool joined = power && join;
  if (was_powered == power && was_joined == joined && !tell) return;
  {
    shm::Hold hold(g_shared->lock);
    if (was_powered != power) push_80211_event_locked(kEvtPowerChanged);
    if (was_joined != joined || tell) {
      const LinkChangedData lc = link_data(joined);
      // The link first: its event has the strength of the signal, and SpringBoard asks wifid for
      // that as soon as the network has changed, and not again.
      push_80211_event_locked(kEvtLinkChanged, &lc, sizeof lc);
      push_80211_event_locked(kEvtSsidChanged);
      push_80211_event_locked(kEvtBssidChanged);
      if (joined) push_assoc_done_locked(1);
      push_dl_event_locked(joined ? kKevDlLinkOn : kKevDlLinkOff);
      push_inet_event_locked(joined ? kKevInetNewAddr : kKevInetAddrDeleted, addr, mask);
    }
  }
  shm::futex_wake_all(&g_shared->event_seq);
  if (was_joined != joined) route_changed();
  logf("ikernel: Wi-Fi %s", !power ? "off" : joined ? "on" : "on, not on its network");
}

Sys handle_set_a80211(const A80211Req& req) {
  switch (req.req_type) {
    case 10:   // SCAN_REQ
    case 86: { // SCAN_REQ_MULTIPLE
      uint32_t ch_count = 0;
      uint32_t ch_list[kMaxScanChannels]{};
      // SCAN_REQ (10) carries the channel count at +0x44 and 12-byte A80211Channel entries from +0x48.
      if (req.req_type == 10 && req.req_data && req.req_len >= 0x48) {
        uint32_t n = 0;
        if (!trap::copy_in(&n, req.req_data + 0x44, 4)) return Sys::fail(d::EFAULT_);
        uint32_t avail = (req.req_len - 0x48) / sizeof(A80211Channel);
        ch_count = std::min<uint32_t>({n, avail, static_cast<uint32_t>(kMaxScanChannels)});
        for (uint32_t i = 0; i < ch_count; ++i) {
          A80211Channel ch{};
          if (!trap::copy_in(&ch, req.req_data + 0x48 + i * sizeof ch, sizeof ch)) return Sys::fail(d::EFAULT_);
          ch_list[i] = ch.channel;
        }
      }
      if (g_shared) {
        {
          shm::Hold hold(g_shared->lock);
          g_shared->scan_index = 0;
          g_shared->scan_channel_count = ch_count;
          if (ch_count) memcpy(g_shared->scan_channels, ch_list, ch_count * sizeof(uint32_t));
          push_80211_event_locked(kEvtScanDone);
        }
        shm::futex_wake_all(&g_shared->event_seq);
      }
      return Sys::ok();
    }
    case 19: {  // POWER: {version, radios, state of each}
      uint32_t ask[3] = {};
      if (!req.req_data || req.req_len < sizeof ask) return Sys::fail(d::EINVAL_);
      if (!trap::copy_in(ask, req.req_data, sizeof ask)) return Sys::fail(d::EFAULT_);
      // Wi-Fi turned on joins its network by itself: wifid would look for a network it knows, and
      // this one has never been joined by hand.
      change(ask[2] != 0, ask[2] != 0);
      return Sys::ok();
    }
    case 20:  // ASSOCIATE
      if (!powered()) return Sys::fail(d::ENXIO_);
      change(true, true, true);
      return Sys::ok();
    case 22:  // DISASSOCIATE
      // A watch's wifid leaves its network whenever nothing asks for Wi-Fi, as a watch has its
      // iPhone's to use. This one has no iPhone, and stays.
      if (!identity::watch()) change(powered(), false);
      return Sys::ok();
    case 5:   // POWERSAVE
    case 28:  // LOCALE
    case 50:  // COUNTRY_CODE
      return Sys::ok();
    default:
      ILOG(kMissing, "SIOCSA80211 type=%d val=%d len=%u", req.req_type, req.req_val, req.req_len);
      return Sys::ok();
  }
}

}  // namespace

void init() {
  g_shared = new (shm::alloc(sizeof(Shared))) Shared();
  route_changed();
}

bool enabled() { return g_shared != nullptr; }
bool powered() { return g_shared && g_shared->powered.load(std::memory_order_acquire); }
bool associated() { return powered() && g_shared->associated.load(std::memory_order_acquire); }

int open_kev_socket() {
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, pair) != 0) return -1;
  int write_fd = fcntl(pair[1], F_DUPFD_CLOEXEC, 920);
  close(pair[1]);
  if (write_fd < 0) {
    close(pair[0]);
    return -1;
  }
  std::lock_guard<std::mutex> hold(g_kev_lock);
  g_kev_sockets.push_back(KevSocket{pair[0], write_fd, 0, 0, 0, false});
  ensure_kev_watcher_locked();
  return pair[0];
}

bool set_kev_filter(int fd, uint64_t arg, Sys* out) {
  uint32_t req[3];
  if (!arg || !trap::copy_in(req, arg, sizeof req)) {
    *out = Sys::fail(d::EFAULT_);
    return true;
  }
  int notify_fd = -1;
  {
    std::lock_guard<std::mutex> hold(g_kev_lock);
    for (auto& s : g_kev_sockets) {
      if (s.guest_fd == fd) {
        s.vendor = req[0];
        s.kev_class = req[1];
        s.kev_subclass = req[2];
        s.filtered = true;
        if ((s.vendor == 0 || s.vendor == kKevVendorApple) && s.kev_class == kKevClassIeee80211 &&
            (s.kev_subclass == 0 || s.kev_subclass == kKevSubclass80211))
          notify_fd = s.write_fd;
        break;
      }
    }
  }
  // When an IEEE 802.11 listener subscribes while already associated, deliver an initial
  // LINK_CHANGED carrying the current RSSI/SNR so wifid updates status bar bars immediately.
  if (notify_fd >= 0) {
    if (associated()) {
      const LinkChangedData lc = link_data(true);
      uint8_t pkt[sizeof(KevHeader) + 16 + sizeof(LinkChangedData)] = {};
      KevHeader hdr{};
      hdr.total_size = sizeof pkt;
      hdr.vendor_code = kKevVendorApple;
      hdr.kev_class = kKevClassIeee80211;
      hdr.kev_subclass = kKevSubclass80211;
      hdr.id = g_kev_id_counter++;
      hdr.event_code = kEvtLinkChanged;
      memcpy(pkt, &hdr, sizeof hdr);
      memcpy(pkt + sizeof hdr, "en0", 4);
      memcpy(pkt + sizeof hdr + 16, &lc, sizeof lc);
      std::lock_guard<std::mutex> hold(g_kev_lock);
      for (const auto& s : g_kev_sockets)  // (still there: another thread may have closed it)
        if (s.guest_fd == fd && s.write_fd == notify_fd) send(notify_fd, pkt, sizeof pkt, MSG_DONTWAIT | MSG_NOSIGNAL);
    }
  }
  *out = Sys::ok();
  return true;
}

void on_fd_closed(int fd) {
  std::lock_guard<std::mutex> hold(g_kev_lock);
  std::erase_if(g_kev_sockets, [&](const KevSocket& s) {
    if (s.guest_fd != fd) return false;
    close(s.write_fd);
    return true;
  });
}

bool handle_ioctl(int /*fd*/, uint32_t cmd, uint64_t arg, Sys* out) {
  if (!enabled()) return false;
  if (cmd == 0xc02869c9u || cmd == 0x802869c8u) {  // SIOCGA80211 / SIOCSA80211
    A80211Req req{};
    if (!arg || !trap::copy_in(&req, arg, sizeof req)) {
      *out = Sys::fail(d::EFAULT_);
      return true;
    }
    req.if_name[15] = 0;
    if (strcmp(req.if_name, "en0") != 0) {
      *out = Sys::fail(d::ENXIO_);
      return true;
    }
    *out = cmd == 0xc02869c9u ? handle_get_a80211(arg, req) : handle_set_a80211(req);
    return true;
  }
  switch (cmd) {
    case 0x80206910u:  // SIOCSIFFLAGS
    case 0x8040691au:  // SIOCAIFADDR
    case 0x8080691au:  // SIOCAIFADDR_IN6
      *out = Sys::ok();
      return true;
    default:
      return false;
  }
}

void before_fork() {
  g_kev_lock.lock();
}

void after_fork(bool child) {
  if (child) {
    for (const auto& s : g_kev_sockets) close(s.write_fd);
    g_kev_sockets.clear();
    g_kev_watching = false;
  }
  g_kev_lock.unlock();
}

}  // namespace idroid::wifi
