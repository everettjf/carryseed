// SPDX-License-Identifier: GPL-3.0-or-later

// The send right a message is sent with, and MACH_NOTIFY_NO_SENDERS: the right is the
// message's until it is received or destroyed, and then the port may have no senders left.
#include <mach/mach.h>
#include <mach/notify.h>

#include "abi.h"

typedef struct {
  mach_msg_header_t h;
  char body[16];
  mach_msg_trailer_t t;
} plain_t;

static mach_port_t port(int send) {
  mach_port_t p = MACH_PORT_NULL;
  mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &p);
  if (send) mach_port_insert_right(mach_task_self(), p, p, MACH_MSG_TYPE_MAKE_SEND);
  return p;
}

static kern_return_t send_msg(mach_port_t to, mach_msg_type_name_t with, mach_port_t reply,
                              mach_msg_type_name_t reply_with, int id) {
  plain_t m = {0};
  m.h.msgh_bits = MACH_MSGH_BITS(with, reply ? reply_with : 0);
  m.h.msgh_size = sizeof m.h + sizeof m.body;
  m.h.msgh_remote_port = to;
  m.h.msgh_local_port = reply;
  m.h.msgh_id = id;
  return mach_msg(&m.h, MACH_SEND_MSG | MACH_SEND_TIMEOUT, m.h.msgh_size, 0, MACH_PORT_NULL, 500, MACH_PORT_NULL);
}

static kern_return_t take(mach_port_t p, mach_msg_size_t size) {
  plain_t m = {0};
  return mach_msg(&m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, size, p, 500, MACH_PORT_NULL);
}

// What waits on the notification port, and the make-send count it tells.
static void heard(const char* key, mach_port_t n, mach_msg_timeout_t ms) {
  struct {
    mach_msg_header_t h;
    NDR_record_t ndr;
    mach_msg_type_number_t count;
    mach_msg_trailer_t t;
  } m = {0};
  kern_return_t kr = mach_msg(&m.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, n, ms, MACH_PORT_NULL);
  if (kr) REC(key, "kr=%#x", kr);
  else REC(key, "id=%d mscount=%u", m.h.msgh_id, m.count);
}

static mach_port_t ask(mach_port_t p) {
  mach_port_t n = port(0), prev = MACH_PORT_NULL;
  mach_port_request_notification(mach_task_self(), p, MACH_NOTIFY_NO_SENDERS, 0, n,
                                 MACH_MSG_TYPE_MAKE_SEND_ONCE, &prev);
  return n;
}

static void senders(const char* key, mach_port_t p) {
  mach_port_status_t st = {0};
  mach_msg_type_number_t cnt = MACH_PORT_RECEIVE_STATUS_COUNT;
  kern_return_t kr = mach_port_get_attributes(mach_task_self(), p, MACH_PORT_RECEIVE_STATUS, (mach_port_info_t)&st, &cnt);
  REC(key, "kr=%d srights %d queued %u nsrequest %d", kr, st.mps_srights, st.mps_msgcount, st.mps_nsrequest);
}

int main(void) {
  mach_port_t self = mach_task_self();

  // Copied for the message; the sender's own right goes after the message is taken.
  mach_port_t p = port(1), n = ask(p);
  REC("copy send", "kr=%#x", send_msg(p, MACH_MSG_TYPE_COPY_SEND, 0, 0, 1));
  REC("copy send, taken", "kr=%#x", take(p, sizeof(plain_t)));
  senders("copy send, taken, senders", p);
  heard("copy send, taken, right kept", n, 50);
  mach_port_deallocate(self, p);
  heard("copy send, taken, right given up", n, 500);
  senders("copy send, at the end", p);

  // The sender's right goes while the message still waits: its own keeps the port.
  p = port(1), n = ask(p);
  send_msg(p, MACH_MSG_TYPE_COPY_SEND, 0, 0, 2);
  mach_port_deallocate(self, p);
  heard("queued, right given up", n, 50);
  senders("queued, senders", p);
  take(p, sizeof(plain_t));
  heard("queued, then taken", n, 500);

  // Several messages: the last one taken.
  p = port(1), n = ask(p);
  for (int i = 0; i < 3; ++i) send_msg(p, MACH_MSG_TYPE_COPY_SEND, 0, 0, 3);
  mach_port_deallocate(self, p);
  take(p, sizeof(plain_t));
  take(p, sizeof(plain_t));
  heard("two of three taken", n, 50);
  take(p, sizeof(plain_t));
  heard("three of three taken", n, 500);

  // The sender's only right is moved into the message.
  p = port(1), n = ask(p);
  REC("move send", "kr=%#x", send_msg(p, MACH_MSG_TYPE_MOVE_SEND, 0, 0, 4));
  heard("move send, queued", n, 50);
  take(p, sizeof(plain_t));
  heard("move send, taken", n, 500);

  // Made for the message from the receive right.
  p = port(1), n = ask(p);
  mach_port_t only = port(0);
  mach_port_t m = ask(only);
  heard("no sender yet", m, 50);
  REC("make send", "kr=%#x", send_msg(p, MACH_MSG_TYPE_MAKE_SEND, 0, 0, 5));
  mach_port_deallocate(self, p);
  heard("make send, queued", n, 50);
  take(p, sizeof(plain_t));
  heard("make send, taken", n, 500);

  // A send-once right is no sender.
  p = port(1), n = ask(p);
  REC("make send-once", "kr=%#x", send_msg(p, MACH_MSG_TYPE_MAKE_SEND_ONCE, 0, 0, 6));
  mach_port_deallocate(self, p);
  heard("send-once message queued, right given up", n, 500);

  // Too large for the buffer without MACH_RCV_LARGE: destroyed.
  p = port(1), n = ask(p);
  send_msg(p, MACH_MSG_TYPE_MOVE_SEND, 0, 0, 7);
  REC("too large", "kr=%#x", take(p, sizeof(mach_msg_header_t)));
  heard("too large, destroyed", n, 500);

  // The message carries a right to its own port as the reply port.
  p = port(1), n = ask(p);
  send_msg(p, MACH_MSG_TYPE_MOVE_SEND, p, MACH_MSG_TYPE_MAKE_SEND, 8);
  take(p, sizeof(plain_t));
  heard("reply right to the same port", n, 50);
  senders("reply right to the same port, senders", p);
  mach_port_deallocate(self, p);
  heard("reply right to the same port, given up", n, 500);

  // A message whose port dies with it queued takes the right it carries along.
  p = port(1);
  mach_port_t c = port(1);
  n = ask(c);
  send_msg(p, MACH_MSG_TYPE_COPY_SEND, c, MACH_MSG_TYPE_MOVE_SEND, 9);
  heard("carried by a queued message", n, 50);
  mach_port_mod_refs(self, p, MACH_PORT_RIGHT_RECEIVE, -1);
  heard("carried by a message whose port died", n, 500);
  ABI_END();
  return 0;
}
