#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu

source_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH='' cd -- "$source_dir/../.." && pwd)
output_dir="$repo_dir/build/mac-panel"
mode=${1:-}
case "$mode" in
    --lab) output_dir="$repo_dir/build/lab-panel"; set -- -D CARRYSEED_LAB ;;
    "") set -- ;;
    *) echo "usage: $0 [--lab]" >&2; exit 2 ;;
esac
mkdir -p "$output_dir"
module_cache=$(mktemp -d "$source_dir/.module-cache.XXXXXXXX")
trap 'rm -rf "$module_cache"' EXIT
swiftc "$@" -O -target arm64-apple-macos27 -framework AVFoundation -framework WebKit -module-cache-path "$module_cache" \
    "$source_dir/DeviceChrome.swift" "$source_dir/Models.swift" "$source_dir/Devices.swift" "$source_dir/Snapshots.swift" "$source_dir/SnapshotsWindow.swift" "$source_dir/HomeWindow.swift" \
    "$source_dir/DeviceFiles.swift" "$source_dir/FilesWindow.swift" "$source_dir/AppStoreWindow.swift" "$source_dir/StoreCompatibility.swift" \
    "$source_dir/GuestVM.swift" "$source_dir/MapPicker.swift" "$source_dir/MotionSensors.swift" "$source_dir/SeedView.swift" \
    "$source_dir/CameraLink.swift" "$source_dir/ControlService.swift" "$source_dir/Assistant.swift" "$source_dir/AssistantRecord.swift" \
    "$source_dir/AssistantVoice.swift" "$source_dir/AssistantPanel.swift" "$source_dir/main.swift" -o "$output_dir/mac-panel"

# The same binary as an application bundle, so that macOS gives it a name, a Dock icon
# and an identity that accessibility tools can address: open build/mac-panel/Carryseed.app
app="$output_dir/Carryseed.app/Contents"
mkdir -p "$app/MacOS"
cp "$output_dir/mac-panel" "$app/MacOS/mac-panel"
# The `carryseed` command, through which agents reach the app's device control service.
swiftc -O -target arm64-apple-macos27 -module-cache-path "$module_cache" \
    "$source_dir/cli/main.swift" "$source_dir/cli/TweakProject.swift" "$source_dir/cli/AppProject.swift" -o "$app/MacOS/carryseed"
cp "$source_dir/Info.plist" "$app/Info.plist"
# The model table (tools/fwprep/devices.json: fwprep embeds it and the VM's image has it too),
# which the binary just built must be able to read (Models.swift).
mkdir -p "$app/Resources"
cp "$repo_dir/tools/fwprep/devices.json" "$app/Resources/devices.json"
cp "$repo_dir/compatibility/compatibility.json" "$app/Resources/"
# The skill for coding agents, which `carryseed skill` prints and installs.
mkdir -p "$app/Resources/skills/carryseed"
cp "$repo_dir/skills/carryseed/SKILL.md" "$app/Resources/skills/carryseed/SKILL.md"
"$output_dir/mac-panel" --check-models "$app/Resources/devices.json" >/dev/null
# The icon, from icon.svg.
icon="$app/Resources/Carryseed.icns"
if [ ! -s "$icon" ] || [ "$source_dir/icon.svg" -nt "$icon" ] || [ "$source_dir/render-icon.swift" -nt "$icon" ]; then
    iconset="$module_cache/Carryseed.iconset"
    mkdir -p "$iconset" "$app/Resources"
    swift -module-cache-path "$module_cache" "$source_dir/render-icon.swift" "$source_dir/icon.svg" "$iconset"
    iconutil -c icns -o "$icon" "$iconset"
fi

vm="$repo_dir/build/vm"
resources="$app/Resources/vm"
rm -rf "$resources"
if [ ! -f "$vm/Image" ] || [ ! -f "$vm/rootfs.img" ]; then
    echo "Missing build/vm/Image or rootfs.img (docs/vm.md)." >&2
    exit 1
fi
mkdir -p "$resources"
cp "$vm/Image" "$vm/rootfs.img" "$resources/"
version=$(cat "$vm/kernel-version.txt")
fragment="$vm/kernel.fragment"
[ -f "$fragment" ] || fragment="$repo_dir/vm/kernel.config"
cp "$fragment" "$resources/kernel.fragment"
cp "$repo_dir"/vm/patches/*.patch "$resources/"
if [ -f "$vm/kernel.config" ]; then cp "$vm/kernel.config" "$resources/"; fi
if [ -f "$vm/COPYING.linux" ]; then
    cp "$vm/COPYING.linux" "$resources/"
elif [ -f "$vm/src/linux-$version.tar.xz" ]; then
    tar -xOf "$vm/src/linux-$version.tar.xz" "linux-$version/LICENSES/preferred/GPL-2.0" > "$resources/COPYING.linux"
fi
cat > "$resources/SOURCES.txt" <<SOURCES
Linux $version (GPL-2.0-only), with the patches beside this file:
https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$version.tar.xz
See kernel.config for the full configuration and kernel.fragment for the overrides.
Build instructions and scripts: docs/vm.md and vm/build-kernel.sh in Carryseed.
SOURCES
"$source_dir/bundle-gpu.sh" "$mode"
codesign -f -s - --entitlements "$source_dir/Carryseed.entitlements" "$output_dir/Carryseed.app"
if [ "$mode" = --lab ]; then
    git -C "$repo_dir" rev-parse HEAD > "$output_dir/lab.commit"
fi
