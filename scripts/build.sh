#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds ikernel on arm64 Linux into build/linux, as the VM's image does (Dockerfile). It is
# static, so another arm64 Linux machine can run it.
set -e
cd "$(dirname "$0")/.."
cmake -S . -B build/linux -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo >/dev/null
cmake --build build/linux
