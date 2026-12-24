// SPDX-License-Identifier: GPL-3.0-or-later

// POSIX_SPAWN_START_SUSPENDED: the new program is held before its first instruction until
// SIGCONT, one that is put in place of the caller (POSIX_SPAWN_SETEXEC) as well. launchd starts
// an app that waits for a debugger so.
#include <spawn.h>
#include <string.h>

#include "abi.h"

extern char** environ;
static char* program;

static int spawn_held(pid_t* pid, short flags) {
  posix_spawnattr_t attr;
  posix_spawnattr_init(&attr);
  posix_spawnattr_setflags(&attr, POSIX_SPAWN_START_SUSPENDED | flags);
  char* args[] = {program, "held", NULL};
  int err = posix_spawn(pid, program, NULL, &attr, args, environ);
  posix_spawnattr_destroy(&attr);
  return err;
}

static void look(const char* before, const char* after, pid_t pid) {
  int st = 0;
  usleep(300 * 1000);
  REC(before, "%s", waitpid(pid, &st, WNOHANG) == 0 ? "held" : "ran");
  kill(pid, SIGCONT);
  if (waitpid(pid, &st, 0) == pid && WIFEXITED(st)) REC(after, "exit %d", WEXITSTATUS(st));
  else REC(after, "status %#x", st);
}

int main(int argc, char** argv) {
  if (argc > 1 && !strcmp(argv[1], "held")) return 42;
  program = argv[0];
  pid_t pid;
  int err = spawn_held(&pid, 0);
  REC("spawn", "err=%d", err);
  if (!err) look("spawned", "spawned, continued", pid);
  fflush(stdout);
  pid = fork();
  if (pid == 0) {
    pid_t none;
    _exit(spawn_held(&none, POSIX_SPAWN_SETEXEC));
  }
  look("in place", "in place, continued", pid);
  ABI_END();
  return 0;
}
