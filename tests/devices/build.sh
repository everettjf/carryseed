#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds what check.py puts on the devices, with Xcode's SDKs -> build/devices/SYSTEM.{ipa,tool}.
set -eu
cd "$(dirname "$0")/../.."
O=build/devices
rm -rf "$O"
mkdir -p "$O"
build() {  # system sdk target platform families extra-key
  app="$O/$1/Payload/Check.app"
  mkdir -p "$app"
  xcrun -sdk "$2" swiftc -parse-as-library -O -target "$3" tests/devices/Check.swift -o "$app/Check"
  xcrun -sdk "$2" clang -target "$3" -O1 -Wall -framework CoreFoundation tests/devices/tool.c -o "$O/$1.tool"
  codesign -f -s - --entitlements tests/devices/tool.entitlements "$O/$1.tool" 2>/dev/null
  cat > "$app/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.carryseed.check</string>
<key>CFBundleExecutable</key><string>Check</string>
<key>CFBundleName</key><string>Check</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>${3##*[a-z]}</string>
<key>CFBundleSupportedPlatforms</key><array><string>$4</string></array>
<key>DTPlatformName</key><string>$2</string>
<key>UIDeviceFamily</key><array>$5</array>
$6
</dict></plist>
P
  codesign -f -s - "$app" 2>/dev/null
  (cd "$O/$1" && zip -qrX "../$1.ipa" Payload)
  rm -rf "${O:?}/$1"
}
SCENE='<key>UILaunchScreen</key><dict/><key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>'
TURNS='<key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationPortrait</string><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string><string>UIInterfaceOrientationPortraitUpsideDown</string></array>'
build ios iphoneos arm64-apple-ios17.0 iPhoneOS '<integer>1</integer><integer>2</integer>' "$SCENE$TURNS"
build visionos xros arm64-apple-xros2.0 XROS '<integer>7</integer>' "$SCENE"
build tvos appletvos arm64-apple-tvos17.0 AppleTVOS '<integer>3</integer>' "$SCENE"
build watchos watchos arm64-apple-watchos27.0 WatchOS '<integer>4</integer>' '<key>WKApplication</key><true/><key>WKWatchOnly</key><true/>'
ls -l "$O"
