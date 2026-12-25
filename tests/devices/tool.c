// SPDX-License-Identifier: GPL-3.0-or-later
// The program tests/devices/check.py pushes to a device and runs there: `check-tool WORD` says where it
// is, `check-tool watch` changes files in a folder it watches, and beside it, and says what it heard,
// `check-tool wifi` says which network it is on and whether it gets through, with Wi-Fi off too, and
// whether it joins again after Control Center's button.
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <unistd.h>

static void heard(const void *stream, void *info, size_t n, void *paths, const uint32_t *flags, const uint64_t *ids) {
  for (size_t i = 0; i < n; i++) printf("heard %s\n", strrchr(((char **)paths)[i], '/') + 1);
}

static void make(const char *folder, const char *name) {
  char path[256];
  snprintf(path, sizeof path, "%s/%s", folder, name);
  int fd = open(path, O_CREAT | O_WRONLY, 0644);
  write(fd, "x", 1);
  close(fd);
}

static int watch(void) {
  // (FSEvents is no framework of the SDKs of these systems.)
  void *lib = dlopen("/System/Library/PrivateFrameworks/FSEvents.framework/FSEvents", RTLD_NOW);
  void *(*create)(void *, void *, void *, CFArrayRef, uint64_t, double, uint32_t) = lib ? dlsym(lib, "FSEventStreamCreate") : NULL;
  void (*queue)(void *, dispatch_queue_t) = lib ? dlsym(lib, "FSEventStreamSetDispatchQueue") : NULL;
  int (*start)(void *) = lib ? dlsym(lib, "FSEventStreamStart") : NULL;
  if (!create || !queue || !start) return printf("no FSEvents\n"), 1;
  static char in[] = "/private/var/mobile/check-in.XXXXXX", out[] = "/private/var/mobile/check-out.XXXXXX";
  if (!mkdtemp(in) || !mkdtemp(out)) return perror("mkdtemp"), 1;
  CFStringRef path = CFStringCreateWithCString(NULL, in, kCFStringEncodingUTF8);
  CFArrayRef paths = CFArrayCreate(NULL, (const void **)&path, 1, &kCFTypeArrayCallBacks);
  void *stream = create(NULL, heard, NULL, paths, UINT64_MAX /* since now */, 0.1, 0x10 /* each file */);
  queue(stream, dispatch_get_main_queue());
  if (!start(stream)) return printf("the stream does not start\n"), 1;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ make(in, "inside"), make(out, "outside"); });
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    char inside[256], outside[256];
    snprintf(inside, sizeof inside, "%s/inside", in), snprintf(outside, sizeof outside, "%s/outside", out);
    unlink(inside), unlink(outside), rmdir(in), rmdir(out);
    exit(0);
  });
  dispatch_main();
}

static int reaches(void) {
  struct addrinfo want = {.ai_socktype = SOCK_STREAM}, *found = NULL;
  int done = getaddrinfo("captive.apple.com", "80", &want, &found);
  if (done != 0) return printf("(no address: %s)\n", gai_strerror(done)), 0;
  for (struct addrinfo *a = found; a && !done; a = a->ai_next) {
    int fd = socket(a->ai_family, a->ai_socktype, 0);
    done = connect(fd, a->ai_addr, a->ai_addrlen) == 0;
    if (!done) printf("(no connection: %s)\n", strerror(errno));
    close(fd);
  }
  freeaddrinfo(found);
  return done;
}

static int wifi(void) {
  // (MobileWiFi is no framework of the SDKs.)
  void *lib = dlopen("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi", RTLD_NOW);
  void *(*create)(CFAllocatorRef, int) = lib ? dlsym(lib, "WiFiManagerClientCreate") : NULL;
  // (Settings' switch. WiFiManagerClientSetPower lasts only until wifid reads its settings again,
  // which it does when it leaves a known network.)
  void (*set)(void *, CFStringRef, CFTypeRef) = lib ? dlsym(lib, "WiFiManagerClientSetProperty") : NULL;
  CFArrayRef (*devices)(void *) = lib ? dlsym(lib, "WiFiManagerClientCopyDevices") : NULL;
  void *(*network)(void *) = lib ? dlsym(lib, "WiFiDeviceClientCopyCurrentNetwork") : NULL;
  CFStringRef (*name)(void *) = lib ? dlsym(lib, "WiFiNetworkGetSSID") : NULL;
  // What Control Center's button does: leave the network and join none, and join again.
  void (*leave)(void *) = lib ? dlsym(lib, "WiFiDeviceClientDisassociate") : NULL;
  void (*disable)(void *) = lib ? dlsym(lib, "WiFiManagerClientDisableUserAutoJoin") : NULL;
  void (*enable)(void *) = lib ? dlsym(lib, "WiFiManagerClientEnableUserAutoJoin") : NULL;
  if (!leave || !disable || !enable || !create || !set || !devices || !network || !name) return printf("no MobileWiFi\n"), 1;
  void *manager = create(NULL, 0);
  CFArrayRef all = manager ? devices(manager) : NULL;
  if (!all || !CFArrayGetCount(all)) return printf("no Wi-Fi device\n"), 1;
  void *device = (void *)CFArrayGetValueAtIndex(all, 0);
  static const char *const when[] = {"first", "off", "again", "left", "joined"};
  for (int i = 0; i < 5; i++) {
    if (i == 1 || i == 2) set(manager, CFSTR("AllowEnable"), i == 2 ? kCFBooleanTrue : kCFBooleanFalse);
    if (i == 3) disable(manager), leave(device);
    if (i == 4) enable(manager);
    void *on = network(device);
    for (int s = 0; !on != i % 2 && s < 30; s++) sleep(1), on = network(device);  // (none at 1 and 3)
    if (i) sleep(i % 2 ? 3 : 5);  // (for its address and DNS)
    char text[64] = "none";
    if (on) CFStringGetCString(name(on), text, sizeof text, kCFStringEncodingUTF8);
    printf("%s: network %s, %s\n", when[i], text, reaches() ? "online" : "offline");
  }
  return 0;
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (argc > 1 && !strcmp(argv[1], "watch")) return watch();
  if (argc > 1 && !strcmp(argv[1], "wifi")) return wifi();
  struct utsname u;
  if (uname(&u) != 0) return 1;
  printf("check-tool %s %s %s\n", u.sysname, u.machine, argc > 1 ? argv[1] : "");
  return 0;
}
