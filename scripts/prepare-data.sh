#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Makes what the restore process leaves on a device and the firmware image does not carry:
# the Data volume's directories, the disk, the persona manifest, a finished Setup
# Assistant, no lock screen, the daemons of missing hardware off. That is `fwprep data`
# (tools/fwprep/data.go, which says why each is there; the VM's install runs the same
# code), run here on this machine's root (scripts/device.sh). It keeps what a boot has made
# since, and runs before every run (run.sh).
# IDROID_LOCKSCREEN=1 leaves the phone's lock screen.
set -e
cd "$(dirname "$0")/.."
. scripts/device.sh
scripts/build-fwprep.sh
dput build/host/fwprep "$D/fwprep"
exec "$D/fwprep" data -root "$D/root" -ikernel "$IK" ${IDROID_LOCKSCREEN:+-lockscreen}
