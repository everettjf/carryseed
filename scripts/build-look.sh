#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds what `carryseed views` and `carryseed classes` look with (guest/look) into
# build/guest-look: a program run in iOS and a tweak for SpringBoard and apps. The VM's image
# carries them; docker/web-panel.py puts them into iOS when they are first asked for.
set -e
cd "$(dirname "$0")/.."
O=build/guest-look
mkdir -p "$O"
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -fobjc-arc \
  -framework Foundation guest/look/program.m -o "$O/carryseed-look"
xcrun -sdk iphoneos clang -arch arm64e -arch arm64 -miphoneos-version-min=15.0 -O1 -Wall -fobjc-arc \
  -dynamiclib -framework UIKit -framework Foundation -framework CoreGraphics guest/look/tweak.m -o "$O/CarryseedLook.dylib"
cp guest/look/CarryseedLook.plist "$O/"
for file in carryseed-look CarryseedLook.dylib; do codesign -f -s - "$O/$file" 2>/dev/null; done
ls -l "$O"
