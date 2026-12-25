// SPDX-License-Identifier: GPL-3.0-or-later

// Vouchers in messages (msgh_voucher_port): who gets one, what a send refuses, and what is
// left of the sender's right. The voucher is made of the task's own bank attribute, as
// libdispatch makes its task voucher; which persona it names is the machine's own affair.
// The key and command numbers are XNU's osfmk/mach/mach_voucher_types.h and bank_types.h.
#include <errno.h>
#include <mach/mach.h>
#include <string.h>
#include <sys/event.h>
#include <unistd.h>

#include "abi.h"

typedef struct {
  mach_msg_header_t h;
  uint8_t trailer[256];
} Msg;

static mach_port_t port;

static mach_port_t voucher(void) {
  struct { uint32_t key, command, previous, size; } recipe = {3 /* BANK */, 610 /* BANK_CREATE */, 0, 0};
  mach_port_t v = 0;
  kern_return_t kr = host_create_mach_voucher(mach_host_self(), (mach_voucher_attr_raw_recipe_array_t)&recipe, sizeof recipe, &v);
  if (kr || !v) REC("no voucher", "kr=%#x", kr);
  return v;
}

static int refs(mach_port_t name) {
  mach_port_urefs_t n = 0;
  return mach_port_get_refs(mach_task_self(), name, MACH_PORT_RIGHT_SEND, &n) ? -1 : (int)n;
}

static kern_return_t send(mach_port_t to, int disposition, mach_port_t v) {
  Msg m = {.h = {.msgh_bits = MACH_MSGH_BITS_SET(MACH_MSG_TYPE_COPY_SEND, 0, disposition, 0),
                 .msgh_size = sizeof m.h, .msgh_remote_port = to, .msgh_voucher_port = v, .msgh_id = 7}};
  return mach_msg(&m.h, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m.h, 0, 0, 100, 0);
}

static void take(const char* key, int options, mach_port_t sent) {
  Msg m;
  memset(&m, 0, sizeof m);
  kern_return_t kr = mach_msg(&m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT | options, 0, sizeof m, port, 100, 0);
  mach_port_t got = m.h.msgh_voucher_port;
  REC(key, "kr=%#x disposition=%d voucher=%s size=%u", kr, (int)MACH_MSGH_BITS_VOUCHER(m.h.msgh_bits),
      !got ? "none" : got == sent ? "the same name" : "another name", m.h.msgh_size);
}

int main(void) {
  mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
  mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
  mach_port_t v = voucher();
  int before = refs(v);

  REC("copy", "kr=%#x left=%d", send(port, MACH_MSG_TYPE_COPY_SEND, v), refs(v) - before);
  take("copy, asked for", MACH_RCV_VOUCHER, v);
  REC("rights, copy, asked for", "%+d", refs(v) - before);
  REC("copy again", "kr=%#x", send(port, MACH_MSG_TYPE_COPY_SEND, v));
  take("copy, not asked for", 0, v);
  REC("rights, copy, not asked for", "%+d", refs(v) - before);
  mach_port_mod_refs(mach_task_self(), v, MACH_PORT_RIGHT_SEND, 1);
  before = refs(v);
  REC("move", "kr=%#x left=%+d", send(port, MACH_MSG_TYPE_MOVE_SEND, v), refs(v) - before);
  take("move, asked for", MACH_RCV_VOUCHER, v);
  REC("rights, move, asked for", "%+d", refs(v) - before);

  REC("null name", "kr=%#x", send(port, MACH_MSG_TYPE_COPY_SEND, 0));
  take("null name, asked for", MACH_RCV_VOUCHER, v);
  REC("null name again", "kr=%#x", send(port, MACH_MSG_TYPE_MOVE_SEND, 0));
  take("null name, not asked for", 0, v);
  REC("no disposition", "kr=%#x", send(port, 0, v));
  take("no disposition, asked for", MACH_RCV_VOUCHER, v);
  REC("no disposition again", "kr=%#x", send(port, 0, v));
  take("no disposition, not asked for", 0, v);

  before = refs(port);
  REC("a port that is no voucher", "kr=%#x", send(port, MACH_MSG_TYPE_COPY_SEND, port));
  REC("no such name", "kr=%#x", send(port, MACH_MSG_TYPE_COPY_SEND, 0x7ffff03));
  REC("dead name", "kr=%#x", send(port, MACH_MSG_TYPE_COPY_SEND, MACH_PORT_DEAD));
  REC("another disposition", "kr=%#x", send(port, MACH_MSG_TYPE_MAKE_SEND, v));
  REC("no voucher, no destination", "kr=%#x", send(0x7ffff03, MACH_MSG_TYPE_COPY_SEND, port));
  take("nothing was sent", MACH_RCV_VOUCHER, v);
  REC("rights to the destination, refused", "%+d", refs(port) - before);

  int kq = kqueue();
  Msg m;
  memset(&m, 0, sizeof m);
  struct kevent64_s e = {.ident = port, .filter = EVFILT_MACHPORT, .flags = EV_ADD | EV_ONESHOT,
                         .fflags = MACH_RCV_MSG | MACH_RCV_VOUCHER, .ext = {(uint64_t)&m, sizeof m}};
  send(port, MACH_MSG_TYPE_COPY_SEND, v);
  int n = kevent64(kq, &e, 1, &e, 1, 0, &(struct timespec){1, 0});
  REC("by kevent", "n=%d kr=%#x disposition=%d voucher=%s", n, (unsigned)e.fflags,
      (int)MACH_MSGH_BITS_VOUCHER(m.h.msgh_bits), m.h.msgh_voucher_port == v ? "the same name" : "another");

  // From another task, which finds the port as its bootstrap port.
  mach_port_t bootstrap = 0;
  task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap);
  task_set_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, port);
  pid_t child = fork();
  if (child == 0) {
    mach_port_t found = 0;
    task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &found);
    _exit(send(found, MACH_MSG_TYPE_MOVE_SEND, voucher()) != 0);
  }
  task_set_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, bootstrap);
  int st = -1;
  waitpid(child, &st, 0);
  REC("sent by a child", "status=%d", st);
  take("from a child", MACH_RCV_VOUCHER, v);

  before = refs(v);
  send(port, MACH_MSG_TYPE_COPY_SEND, v);
  mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
  REC("rights, unread, its port gone", "%+d", refs(v) - before);
  ABI_END();
  return 0;
}
