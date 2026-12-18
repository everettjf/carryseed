#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# gpu-host for the Mac (the GPU mode): reims-vgpu's own dist (cargo xtask dist, with
# gpu/patches/reims-vgpu applied by scripts/gpu-sources.sh), and gpu-host over it with the Mac's
# display out (gpu/host/display_out_mac.mm), over the library's Metal platform (`cargo xtask
# dist --platform metal`), into reims-vgpu's target/dist-metal/bin, where
# tools/mac-panel/bundle-gpu.sh takes it from. `vulkan` as its argument builds the old Vulkan one
# (through KosmicKrisp) into target/dist-vulkan/bin, which the app no longer carries.
set -eu
platform=${1:-metal}
repo=$(cd "$(dirname "$0")/../.." && pwd)
R="$repo/work/src/reims-vgpu"
D="$R/target/dist-$platform"
(cd "$R" && RUSTFLAGS="${RUSTFLAGS:-} -C target-cpu=apple-m1" cargo xtask dist --platform "$platform")
mkdir -p "$repo/build"
flags="-arch arm64 -mcpu=apple-m1 -std=c++17 -O3 -g -Wall -Wextra -Werror -Wno-unused-parameter"
# The Metal platform pins the guest's GPU addresses where Metal can (gpu-host.cpp, kContextVaBase).
[ "$platform" = metal ] && flags="$flags -DCARRYSEED_GPU_HOST_METAL=1"
xcrun clang++ $flags -fobjc-arc -I "$D/include" -c "$repo/gpu/host/display_out_mac.mm" \
    -o "$repo/build/display_out_mac-$platform.o"
xcrun clang++ $flags -I "$D/include" -I "$R/crates/reims-vgpu-c/include" \
    -I "$R/crates/reims-vgpu-graphics/include" -I "$R/guest/kext/src" -I "$repo/kernel" \
    "$repo/gpu/host/gpu-host.cpp" "$repo/build/display_out_mac-$platform.o" -L "$D/lib" -lreims_vgpu \
    -framework Metal -framework QuartzCore -framework Foundation -framework CoreGraphics -framework CoreVideo \
    -Wl,-rpath,@executable_path/../lib -o "$D/bin/gpu-host"
echo "$D/bin/gpu-host"
