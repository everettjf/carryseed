# SPDX-License-Identifier: GPL-3.0-or-later

# Sourced by the scripts that run ikernel outside the VM, on this machine: arm64 Linux with the
# firmware prepared by fwprep (docs/development.md). Everything is in IDROID_LOCAL_DIR (work/local
# by default) and run by this user.
# Defines D (that directory: root/, disks/, logs), IK (ikernel there), and
#   dput LOCAL PATH  copy a program there: only where the one there differs, put in place whole
#                    (a process running the old one keeps it), executable
#   dkill            end what runs that directory's ikernel; other programs of this user stay
case "$(uname -sm)" in
  "Linux aarch64"|"Linux arm64") ;;
  *) echo "needs arm64 Linux (this is $(uname -sm))" >&2; exit 1 ;;
esac
D="${IDROID_LOCAL_DIR:-$(pwd)/work/local}"
mkdir -p "$D"
D="$(cd "$D" && pwd)"
IK=$D/ikernel
dput() {
  cmp -s "$1" "$2" && return 0
  cp "$1" "$2.new" && chmod 755 "$2.new" && mv "$2.new" "$2"
}
# A guest process shows its program's name, so it is known by its binary, through any thread (an
# exited main thread has no exe link). Until a pass finds none: what forks meanwhile is missed.
dkill() {
  i=0; n=1
  while [ $n -gt 0 ] && [ $i -lt 20 ]; do
    n=0; i=$((i + 1))
    for p in $(ps -o pid= -u "$(id -u)"); do
      for t in /proc/$p/task/*; do
        case "$(readlink "$t/exe" 2>/dev/null)" in
          "$IK"|"$IK (deleted)") kill -9 "$p" 2>/dev/null; n=$((n + 1)); break ;;
        esac
      done
    done
  done
}
