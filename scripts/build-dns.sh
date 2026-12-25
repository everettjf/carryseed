#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

set -eu
cd "$(dirname "$0")/.."
O=build/guest-dns
mkdir -p "$O"
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -fblocks \
  -framework CoreFoundation -framework SystemConfiguration \
  guest/dns/idroid-dns.c -o "$O/idroid-dns"
# Its entitlement lets it publish en0's service to configd as mobile (guest/dns/idroid-dns.c).
codesign -f -s - --entitlements guest/dns/idroid-dns.entitlements "$O/idroid-dns"

# The same daemon for an Apple Vision Pro: visionOS's dyld wants its own platform.
xcrun -sdk xros clang -target arm64e-apple-xros27.0 -O1 -Wall -fblocks \
  -framework CoreFoundation -framework SystemConfiguration \
  guest/dns/idroid-dns.c -o "$O/idroid-dns-xros"
codesign -f -s - --entitlements guest/dns/idroid-dns.entitlements "$O/idroid-dns-xros"

# tvOS's and watchOS's: the phone's build retargeted with vtool (as build-installer.sh's).
for os in tvos watchos; do
  xcrun vtool -set-build-version "$os" 27.0 27.0 -replace -output "$O/idroid-dns-$os" "$O/idroid-dns"
  codesign -f -s - --entitlements guest/dns/idroid-dns.entitlements "$O/idroid-dns-$os"
done

xcrun -sdk macosx clang -arch arm64e -mmacosx-version-min=27.0 -O1 -Wall -fblocks \
  -framework CoreFoundation -framework SystemConfiguration \
  guest/dns/idroid-dns.c -o "$O/idroid-dns-mac"
codesign -f -s - --entitlements guest/dns/idroid-dns.entitlements "$O/idroid-dns-mac"
