<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Carryseed user guide

Carryseed runs the user space of an unmodified iOS firmware (iOS 27.2.1, iPhone 14) on an
Apple Silicon Mac, in its own Linux virtual machine, with no CPU emulation. It is a fork of
[iDroid](https://github.com/tiann/iDroid). This guide covers setting it up and using it. Building
from source for development is in [building.md](building.md).

## What you need

- An Apple silicon Mac with macOS 27 or newer.
- About 40 GB of free disk space and an internet connection for first setup.

## Set up

Open **Carryseed.app**. The app includes Linux and the helpers for networking,
sound and app installation. Docker and Xcode are only needed to build it yourself.
To build your own copy, follow the [Mac build guide](vm.md).

The first time, Carryseed asks which device to make: choose **iPhone** and click
**Create**, then **Start**. Carryseed starts Linux, downloads about 11 GB of firmware from Apple, prepares
iOS and boots the iPhone. An interrupted download can resume. The first boot
migrates the system apps and takes several minutes. The window switches to
the phone screen automatically. Later starts reuse the prepared system.

## Several devices

The Carryseed window (**Window > Devices**, Shift-Command-2) lists your devices
on the left: each one's name and whether it is running, stopped or not set up
yet. Select one to see it on the right, with **Start** (or **Show Window** and
**Stop** while it runs), its memory and CPUs, and **Rename**, **Duplicate**,
**Show in Finder** and **Move to Trash**. Each device runs in a window of its
own that shows only its screen.

**File > New Device** (Command-N), or **New Device** under the list, shows the
models you can add; each says what its first start downloads:

| Model | System | Notes |
| --- | --- | --- |
| iPhone 14 | iOS 27.2.1 | Any Apple silicon Mac. Camera, rotation, Sileo and tweaks. |
| iPhone 18 Pro | iOS 27.2.1 | Needs a newer Mac (see below). 1206×2622. No camera, no Sileo. |
| iPhone Duo | iOS 27.2.1 | Needs a newer Mac. Folded only (see below). |
| iPad mini | iPadOS 27.2.1 | Any Apple silicon Mac. 6th generation, Wi-Fi. No camera. |
| iPad Air | iPadOS 27.2.1 | Any Apple silicon Mac. 11-inch (M4), Wi-Fi, 1640×2360. No camera. |
| Apple Watch Series 9 | watchOS 27.2 | Any Apple silicon Mac. |

**Which models your Mac can run.** The iPhone 18 Pro and
iPhone Duo are built with processor instructions that older Apple silicon chips
do not have, and Carryseed runs iOS's code directly on the Mac's processor. On
a Mac without them these models are dimmed in New Device with "Needs a newer
Mac", and a device of such a model copied from another Mac does not start.
Carryseed asks the Mac itself, so there is no list of chips to keep up with.
The other models run on every Apple silicon Mac.

To get a second iPhone without downloading iOS again, select your
iPhone, stop it, then click **Duplicate**. Each device has its own apps, files
and settings, and they run side by side.

With one device, Carryseed opens it directly. With several, it opens again the
ones running when you quit, or else the device list. Closing a device's window
stops that device.

Each running iPhone uses its memory setting plus 2 GiB for graphics. If your
Mac runs low on memory, stop an iPhone or lower its memory for the next start.

### Apple Watch

Choose **Apple Watch** in New Device for an Apple Watch
Series 9 (41 mm) with watchOS 27.2. Its first start downloads about 5 GB from
Apple and needs about 18 GB of disk. It runs on its own, not paired with an
iPhone, and uses 4 GiB of memory plus 2 GiB for graphics.

| On the Mac | On the watch |
| --- | --- |
| Click, drag | Tap, swipe |
| Scroll wheel or two-finger scroll | Turn the Digital Crown |
| **Home** (toolbar) | Press the Digital Crown |
| **Side Button** (toolbar) | Press the side button |

Like a real watch, the screen goes dark when idle; press **Home** or **Side
Button** to wake it.

### iPhone Duo

Choose **iPhone Duo** in New Device for Apple's foldable iPhone with iOS 27.2.1
(24B91034, its own build). Its first start downloads about 12 GB from Apple and
needs about 36 GB of disk. It is used folded: its outer screen (1398×2034) shows
iOS and takes touches, as on an iPhone. The inner screen and folding are not
there yet, and it has no camera.

### iPad

Choose **iPad mini** (6th generation) or **iPad Air** (11-inch, M4) in New
Device for an iPad with iPadOS 27.2.1. The first start downloads about 10 GB
(mini) or 11 GB (Air) from Apple and needs about 35 to 40 GB of disk. The
window (1488×2266 or 1640×2360) turns with **Device > Rotate Left** and
**Rotate Right**, and iPadOS lays out apps for landscape. The iPads have no
camera for now: the Camera app opens with a black preview. Sileo and its
packages are for the iPhone 14.

## Use it

| On the Mac | On the iPhone |
| --- | --- |
| Click, drag | Tap, swipe |
| Option-drag, or Device > Two-Finger Drag | Pinch and rotate |
| Swipe on a Magic Mouse or trackpad | Drag a finger from the pointer: pan a map, scroll a list, turn a page |
| Option-swipe on a Magic Mouse or trackpad, or pinch on a trackpad | Pinch about the pointer (up zooms in) |
| A mouse's scroll wheel | Scroll |
| Typing | The keyboard, including Command-C/V/A |
| Shift-Command-H | Home |
| Command-L | Side button: lock, and turn the screen off |
| Click on a screen that is off | Wake it, as the side button does |
| Command-Up / Command-Down | Volume (the level shows at the left edge) |
| Command-O | Install an app |
| Command-Left / Command-Right, or Device > Rotate Left / Right | Turn the phone: apps with a landscape layout turn with it |
| Command-comma | Settings (battery level and charging) |

The toolbar has the same commands. iOS starts at its Lock Screen: swipe up from the bottom to
open it (there is no passcode). The volume is iOS's own: the buttons and Control Center set the
level of the sound you hear. iOS takes the Mac's time zone from the Mac app.

## Location

iOS has no GPS here; the Mac app gives it a position. Choose it in Settings > Device > Location
(or Device > Location):

- **Custom** (the default): iOS is at Waikiki, Honolulu, until you choose a place on Apple's map
  (Choose on Map…: click the map, drag the pin, or search for a place) or type a latitude and
  longitude. Carryseed reads nothing of where you are, so macOS asks nothing.
- **This Mac's Location**: macOS asks, when you choose it, whether Carryseed may use your
  location. If you decline, allow it later in System Settings > Privacy & Security > Location
  Services.
- **None**: iOS gets no position.

Each iOS app still asks for permission the first time, as on a phone.

## Compass

A Mac has no motion sensors, so iOS sees a phone lying face up and still. Its top points
the way Settings > Device > Heading says (degrees from magnetic north). Compass and the
apps that use the heading follow the slider as you move it.

## Camera

Choose **Settings > Device > Camera** in Carryseed. Both iOS lenses share one
1280 × 720 source for preview and photos. Videos cannot be recorded yet (they are
saved empty).

- **This Mac's Camera** uses the default camera while iOS has a stream open.
  Allow access when macOS asks. You can change this later in System Settings >
  Privacy & Security > Camera.
- **Video File…** lets you choose a movie. It loops at its original speed and
  is cropped to fill the frame. Carryseed remembers the path, so keep the file in place.
- **None** sends no frames. This is the default when the Mac has no camera,
  and the Mac camera option is then disabled.

## Install an app

Carryseed installs unencrypted `.ipa` files: apps you build yourself or open-source apps. Apps
downloaded from the App Store are encrypted and do not run: Carryseed says so when you add one,
before installing anything.

- Drop one or more `.ipa` files onto the window, or choose Device > Install App… (Command-O), or
  open the files with Carryseed from Finder. Several install one after another; the window shows
  which one is installing ("2 of 3") and lists any that failed, with the reason.
- Installing an app that is already installed updates it and keeps its data.

The new icon appears on the Home Screen when installation finishes. The **Apps** menu lists the
apps you installed: open one, or uninstall it (the app and its data are removed). `guest/hello` is a minimal
sample app (`scripts/build-hello.sh` builds `build/hello/CarryseedHello.ipa`).

## Packages and tweaks (Sileo)

Settings > Packages chooses the kind of packages, **Off** by default: **Rootless** installs the
Sileo package manager and the rootless Procursus packages, with **Tweaks** loading the tweaks you
install into SpringBoard and every app; **RootHide** installs RootHide's, with tweaks only in the
apps you pick with **Choose Apps…**. One kind at a time: to change, remove the packages first. Each
asks before it turns on, and a change applies when iOS restarts. How to set them up and use them is in [Packages and tweaks](packages.md).

## Let an AI operate it

A program you run on the Mac, such as Claude Code, can look at a device's screen and operate
it for you. Turn it on in **Settings > Agents**, run `carryseed skill install` to teach your
agent the `carryseed` command (or connect it to `carryseed mcp`), and ask: see
[Agents](agents.md).

## Stop, restart, start over

Quit Carryseed to shut down Linux. Open it again to resume using your iOS data.
Settings > General shows the CPU and memory allocation and the space used by
`~/Library/Application Support/Carryseed/Devices/<UUID>/data.img`. This sparse disk grows as
needed up to 64 GiB. Resource changes apply at the next start.

**Reset iOS… permanently deletes all apps, files and settings on the built-in
disk.** After confirmation, Carryseed stops Linux, removes the disk and starts
setup again. Back up anything you need first.

## What works

iOS draws with Metal on your Mac's GPU, and the screen goes straight into the window
([details](mac-gpu.md)). Most system apps open and work, Maps included; Weather opens but shows
no forecasts. There is no Apple Account sign-in, so the App Store, iCloud and
FaceTime do not connect. The full list is in [KNOWN-ISSUES.md](../KNOWN-ISSUES.md#carryseed-on-the-mac).

## If something goes wrong

If Linux stops unexpectedly, choose **Show Log** to inspect
`~/Library/Logs/Carryseed/<UUID>/vm.log` and **Restart** to try again. The previous
run is saved as `vm.previous.log`. Check free space and internet access if
setup stalls. If the app says it is incomplete, download it again. The GPU side writes
`~/Library/Logs/Carryseed/<UUID>/gpu-host.log`.

Report problems at <https://github.com/everettjf/carryseed/issues> with relevant
log lines after removing any private information.
