// SPDX-License-Identifier: GPL-3.0-or-later

// A periodic EVFILT_TIMER disabled and enabled again: what it delivers while disabled, and what it
// delivers after an EV_ENABLE (which, as any change of a timer knote, sets the timer anew from the
// change's data and drops a fire held back: one period of data, not the periods it was disabled).
#include <sys/event.h>
#include <unistd.h>

#include "abi.h"

// A period or two, or the periods a sleep of six held: what an event's data counts.
static const char* periods(int n, const struct kevent* ev) {
  if (n != 1) return "no event";
  return ev->data < 3 ? "a period or two" : "the periods while disabled";
}

int main(void) {
  const struct timespec none = {0, 0}, second = {1, 0};
  struct kevent change, ev;
  int kq = kqueue();

  // Added disabled: nothing while disabled; enabled, a period's data.
  EV_SET(&change, 1, EVFILT_TIMER, EV_ADD | EV_DISABLE, 0, 10, NULL);
  REC("add disabled", "%d", kevent(kq, &change, 1, NULL, 0, &none));
  usleep(60000);
  REC("added disabled: events", "%d", kevent(kq, NULL, 0, &ev, 1, &none));
  EV_SET(&change, 1, EVFILT_TIMER, EV_ENABLE, 0, 10, NULL);
  int n = kevent(kq, &change, 1, &ev, 1, &second);
  REC("enabled: data", "%s", periods(n, &ev));

  // Delivered, then disabled for six periods: nothing then; enabled, a period's data again.
  n = kevent(kq, NULL, 0, &ev, 1, &second);
  REC("running: data", "%s", periods(n, &ev));
  EV_SET(&change, 1, EVFILT_TIMER, EV_DISABLE, 0, 10, NULL);
  REC("disable", "%d", kevent(kq, &change, 1, NULL, 0, &none));
  usleep(60000);
  REC("disabled: events", "%d", kevent(kq, NULL, 0, &ev, 1, &none));
  EV_SET(&change, 1, EVFILT_TIMER, EV_ENABLE, 0, 10, NULL);
  n = kevent(kq, &change, 1, &ev, 1, &second);
  REC("enabled again: data", "%s", periods(n, &ev));

  // An EV_ENABLE whose data is 0 sets a timer that is due at once.
  EV_SET(&change, 1, EVFILT_TIMER, EV_DISABLE, 0, 10, NULL);
  kevent(kq, &change, 1, NULL, 0, &none);
  EV_SET(&change, 1, EVFILT_TIMER, EV_ENABLE, 0, 0, NULL);
  n = kevent(kq, &change, 1, &ev, 1, &second);
  REC("enabled with data 0: events", "%d", n);
  close(kq);
  ABI_END();
}
