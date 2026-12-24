<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Developing tweaks

Since 0.9 a device in Carryseed is a place to write tweaks. Build a tweak on the Mac, put it
into iOS with one command, and a few seconds later the command tells you whether SpringBoard
came up with it, while the change is on the device's screen. No jailbroken iPhone, no cable,
and a tweak that crashes SpringBoard is taken out again by itself.

You need not write it yourself: say what should change, and
[your coding agent writes the tweak](#say-what-you-want-your-agent-writes-it) (0.13).

![Developing a tweak on a device: write the hook, build it, carryseed tweak install, SpringBoard restarts, look at the screen and the log; the commands for tweaks and for the inside of iOS; install waits for the result, a crash is undone, logs come to the Mac, one device is chosen on purpose, and iPhone Duo comes first](../site/static/diagrams/tweak-loop.svg)

It works on the iPhones and iPads. iPhone Duo is the model it is developed on first: a tweak
can be tried on both of its screens and with the hinge at any angle, which no phone on your
desk does on command.

This is the first stage of [the plan](https://github.com/everettjf/carryseed/blob/main/PLAN-0.9.md)
for Carryseed as a tweak development platform. Crash reports came in 0.9.11
([below](#reading-a-crash-report)) and an IDE on the device in 0.10.1
([below](#on-the-device-apelin)); tools for reading the system's own code are in
[mtweak](https://mtweak.dev/docs/agent/), and [lldb](app-development.md#debug-it-with-lldb) can join any program of the device.

## Set up, once

1. **A device to develop on.** In the device's **Settings > General**, turn on **Develop on
   this device**. It lets the `carryseed` command, and an agent you let control devices, put
   files into this device's iOS, run programs in it as root, install tweaks and read what its
   apps print. Everything inside that iOS is then open to whoever runs the command; the Mac
   is not, and neither are your other devices. Use a device you keep for development.
2. **Packages and tweaks** for it: **Settings > Packages > Rootless**, with **Tweaks** on
   ([Packages and tweaks](packages.md)).
3. **The command.** In **Settings > Agents** turn on **Let agents see devices' screens** and
   **Let agents control devices**: the `carryseed` command works through the same service
   whether you type it or an agent does.
4. Restart the device, then ready it for tweaks. This installs
   [ElleKit](https://ellekit.space/), which loads them, from its own package source:

   ```sh
   carryseed tweak setup
   ```

   From 0.9.11 to 0.10.16 this stopped with "Unmet dependencies" on a device whose package
   manager is Irisin; update Carryseed, or install ElleKit in Irisin from
   `https://ellekit.space/`.

## Say what you want: your agent writes it

Since 0.13 a coding agent with a shell (Claude Code, Codex, Cursor and others) has all it needs
to go from a sentence to a working tweak. Give it the skill once, with
`carryseed skill install`, and ask:

> In Carryseed, make the big clock on the Lock Screen red.

What it does, and what you see on the device's window as it goes:

1. **Finds what to change.** `carryseed screen` shows it the screen, and
   [`carryseed views`](#find-what-to-hook) the views at the clock with their classes.
2. **Writes it.** `carryseed tweak new` makes a small project to start from, on your Mac.
3. **Puts it in.** `carryseed tweak install dir=` builds it and installs it. The first time a
   tweak goes in, Carryseed saves the whole device by itself as the
   [snapshot](user-guide.md#snapshots) "Before NAME".
4. **Looks**, and changes it until the screen is what you asked for.

A tweak that crashes SpringBoard is taken out again by itself. To undo one that works but that
you do not like, `carryseed tweak remove name=NAME`, or go back to its snapshot in
**Device > Snapshots**. It runs on your own agent and its account; Carryseed sends nothing
anywhere itself. What the agent looks at, the screen's picture and the names of iOS's classes,
goes to its model as anything else it reads does.

## A first tweak

[`examples/tweaks/LockText`](https://github.com/everettjf/carryseed/tree/main/examples/tweaks/LockText)
changes the Lock Screen's "Swipe up to open" to a text of yours. It is one file and builds with
Xcode's iOS SDK alone:

```sh
cd examples/tweaks/LockText
./build.sh
carryseed tweak install file=LockText.dylib
```

```json
{
  "installed" : "LockText",
  "reloaded" : { "com.apple.springboard" : "restarted" },
  "springboard" : "loaded"
}
```

`tweak install` copies the dylib and its filter (`LockText.plist`, beside it) into ElleKit's
folder and restarts what the filter names: SpringBoard starts again, an app is ended so that
you open it afresh. A dylib without a signature is signed ad hoc on the way (iOS loads only
signed code). Where SpringBoard was restarted the command waits for it, about seven seconds,
and says how it went:

| `springboard` | What happened |
| --- | --- |
| `loaded` | SpringBoard is up and the tweak is in it. |
| `not loaded` | SpringBoard is up without it: check the filter and that the dylib has an `arm64e` slice. |
| `crashed` | SpringBoard ended twice with it. The tweak was taken out again (`removed`), SpringBoard is back as before, and `log` holds the last lines the crashed one printed, the exception among them. |
| `not restarted` | No SpringBoard came back in time. After several crashes in about a minute launchd holds SpringBoard back, or restarts iOS, and then the device stops (a second crashing tweak right after the first can do it). Since 0.9.4 the tweak is taken out (`removed`), so it is gone when you start the device again. |
| `hung` | SpringBoard ran but never came up (0.9.1): a constructor that does not return, a deadlock. The tweak was taken out, the stuck SpringBoard ended, and `log` holds what it printed. |

```sh
carryseed screen out=lock.png          # what is on the screen now
carryseed tweak list                   # the tweaks put in this way, what each goes into, and where it is loaded now
carryseed tweak remove name=LockText   # takes it out and restarts the same
```

## On an iPhone Duo

[`examples/tweaks/HingeText`](https://github.com/everettjf/carryseed/tree/main/examples/tweaks/HingeText)
adds the hinge's angle to the Lock Screen's date line, live, on both screens: "Fri Dec 18 · 95°".
It finds the label with one hook and reads the hinge with UIKit's own `UIHingeInteraction`.
Install it, lock the Duo, and move the hinge slider in its window, or from the command line:

```sh
carryseed tweak install file=examples/tweaks/HingeText/HingeText.dylib
carryseed hinge angle=95
carryseed log match=HingeText lines=5
```

[`examples/tweaks/Crease`](https://github.com/everettjf/carryseed/tree/main/examples/tweaks/Crease)
is the playful one: on the open Duo's Home Screen the icons obey the fold. Close the Duo a
little and icons, widgets and the Dock's apps slide down the two halves into the crease; open
it flat and they spring back. It has no hook at all, only `UIHingeInteraction` and transforms.

```sh
carryseed tweak install file=examples/tweaks/Crease/Crease.dylib
carryseed hinge to=flat
carryseed hinge angle=80
```

## Find what to hook

`carryseed views` lists the views the app in front shows, or the Home Screen's process if none is:
each view's class, its frame in points, the view controller it belongs to, and its text. With `x`
and `y`, pixels of the picture `carryseed screen` gives, only what is drawn at that point:

```sh
carryseed views match=DateView             # with this in their class or text, and what they are in
carryseed views x=360 y=295                # at a point
carryseed views match=TimeView read=font,textColor    # and what these properties of them hold
carryseed classes match=LockScreenDate     # iOS's classes with this in their name
carryseed classes name=SBIconView match=label    # one class: its variables, properties and methods
```

`classes` looks in the frameworks the Home Screen, the Lock Screen and apps are made of;
`framework=NAME` names another, and `bundle=BUNDLE` looks in a running app, for classes of its
own. The first `views` puts a small tweak of Carryseed's own in, `CarryseedLook`, and starts
SpringBoard again. It does nothing until it is asked, and `tweak remove name=CarryseedLook`
takes it out. An app that was open before answers once it is ended (`kill`) and opened again.
SwiftUI draws its text and shapes without views of their own, so there the list ends at the view
around them.

## Motion

iOS in Carryseed sees a phone held still, tilted up 15 degrees. For a tweak that reads
CoreMotion, hold it another way or shake it:

```sh
carryseed tilt pitch=90            # upright; 0 is flat on its back
carryseed tilt pitch=45 roll=30    # roll: positive puts the right edge down
carryseed shake                    # 0.7 s from side to side, up to 2.5 g
```

Gravity, attitude and user acceleration in `CMDeviceMotion` follow at once, and it stays as
tilted until you tilt it again.

## Reading what a tweak prints

On a device you develop on, Carryseed keeps what SpringBoard and every app print: `NSLog`
and anything written to stderr or stdout, a tweak's lines among them. What a program logs
with `os_log` alone is not kept: print with `NSLog` in a tweak.

```sh
carryseed log                                   # SpringBoard, the last 200 lines
carryseed log match=LockText                    # only your tweak's lines
carryseed log bundle=com.apple.Preferences      # an app, since it was opened
carryseed log previous=true lines=60            # the run before: a crash's last words
```

The log is of the current run of that program and the one before it, and of the current
start of the device. A log that grows past 8 MB is cut to its last megabyte.

## Reading a crash report

When a program in iOS dies of a fault or an abort (a bad pointer in a tweak, an uncaught
exception, a failed assertion), Carryseed writes a crash report where iOS keeps its own:
`/var/mobile/Library/Logs/CrashReporter/NAME-DATE.ips`, in iOS's format. Tools in iOS that
read that folder find it there, and so does the command:

```sh
carryseed crash list                            # the reports, the newest first
carryseed crash list name=SpringBoard           # one program's (or an app's bundle identifier)
carryseed crash show                            # the newest: why, and the crashed thread's frames
carryseed crash show name=SpringBoard out=/tmp/sb.ips   # and the whole report into a file
```

`crash show` prints why the program ended, the frames of the thread that crashed as image +
offset, and the images loaded that are not the system's: a tweak among the frames is the
likely cause. The frames carry no symbol names; a tool that symbolicates `.ips` reports (Xcode
does, for your own tweak with its dSYM) reads the file `out` saves.

The reports are Carryseed's, not iOS's own: iOS's crash reporter depends on parts of its
kernel that Carryseed does not have, so the kernel stand-in writes the report itself. They
hold less than a real one (no thread names or queues, no bundle identifier), and a program
that another one ends with a signal leaves none. A program that crashes over and over leaves
at most five reports a minute.

Since 0.10.7 a program's own Mach exception handler gets its faults: a port set with
`task_set_exception_ports` is sent the exception message (bad access, bad instruction,
breakpoint), and a handler that answers with success lets the thread go on, with the thread
state it gives. That is what a tweak's hooks that work through breakpoints need, and an app's
own crash reporter. Since 0.10.9 a thread's own handlers (`thread_set_exception_ports`) are
asked first, then the task's.

## Where a hang is

A tweak that does not crash but stops SpringBoard or an app (a loop that never ends, a lock
it waits on itself) leaves no report. `carryseed stacks` (since 0.10.30) asks the process
where each of its threads is now, and it goes on running:

```sh
carryseed stacks                                # the Home Screen: SpringBoard (PineBoard on a TV)
carryseed stacks bundle=com.apple.mobilenotes   # an app
carryseed stacks name=kayokod                   # a daemon, by its program's name
```

The main thread comes first, its frames as image + offset like a crash report's. A tweak's
own image near the top of the main thread is the likely cause; the system's images below it
say what SpringBoard was doing (`SpringBoardHome` while icons move, `UIKitCore` in layout).

## With Theos

A [Theos](https://theos.dev/) project needs nothing changed. Build its package for rootless
and install the `.deb`:

```sh
make package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1
carryseed tweak install file=packages/com.example.mytweak_0.0.1_iphoneos-arm64.deb
```

Carryseed installs it with `dpkg`, restarts what its tweaks go into, and waits for SpringBoard
as above; a package that crashes SpringBoard is removed again. Remove one yourself as any
package: `carryseed exec sh="dpkg -r com.example.mytweak"`, or in the package manager (Irisin, or Sileo on a
device set up before 0.10).

## The commands

| Command | What it does |
| --- | --- |
| `tweak setup` | Installs ElleKit, once per device. |
| `views [bundle=B] [match=TEXT] [x=X y=Y] [read=KEY,KEY] [all=true]` | The views on the screen, with their classes (0.13). |
| `classes match=TEXT`, `classes name=CLASS [match=TEXT]` | iOS's classes, or one with its members; `framework=F` or `bundle=B` for others (0.13). |
| `tweak new name=NAME [bundle=B] [dir=FOLDER]` | Makes a project to start from: source, filter, `build.sh` (0.13). |
| `tweak install dir=FOLDER` | Builds a project (its `build.sh`, or a Theos `Makefile`) and installs what it made (0.13). |
| `tweak install file=X.dylib [filter=X.plist] [name=NAME]` | Puts a loose tweak in, restarts what its filter names, and says how SpringBoard took it. |
| `tweak install file=X.deb` | The same for a package. |
| `tweak list`, `tweak remove name=NAME` | The tweaks, with the programs each is loaded in; takes one out (one that a package installed, by removing the package). |
| `log [bundle=B] [lines=N] [match=TEXT] [previous=true]` | What the Home Screen (SpringBoard; PineBoard on an Apple TV, SurfBoard on a Vision Pro) or an app printed. |
| `crash list`, `crash show [name=N]` | iOS's crash reports: why a program ended, and where. |
| `stacks [bundle=B \| name=PROGRAM]` | Where each thread of a running program is: what a hang is in. |
| `exec [user=mobile] [timeout=S] -- /path/of/program ARGS` | Runs a program in iOS, as root unless `user=mobile`; answers with its output and how it ended. |
| `exec sh="a shell line"` | The same through the packages' shell, with their tools on the path. |
| `push file=FILE path=/path/in/ios [owner=mobile] [mode=755]` | Copies a file of the Mac into iOS (up to 256 MB). |
| `pull path=/path/in/ios file=FILE` | Copies a file of iOS to the Mac. |
| `kill bundle=BUNDLE` | Ends an app, to open it again with `open`. |
| `forward port=N [local=M]`, `forward list`, `forward remove local=M` | Joins this Mac's 127.0.0.1:M to the device's TCP port N (a debug server, an SSH server), until the device stops. |

Each takes `device=NAME` where several devices are running. `carryseed mcp` has the same as
tools (`tweak`, `views`, `classes`, `log`, `crash`, `stacks`, `exec`, `push`, `pull`, `kill`), and the
[skill](agents.md#the-quick-way-paste-a-prompt) teaches an agent the loop. `tweak new` and
`tweak install dir=`, which work on the Mac, are the command's alone.

Before the first install of a tweak or package, the device is saved as the snapshot "Before NAME"
(0.13; about a second). `snapshot=false` leaves it out. The last five snapshots made by
themselves are kept.

## On the device: Apelin

[Apelin](https://github.com/owngoal-dev/Apelin) is an IDE that runs on the device itself: it
downloads Apple's Command Line Tools, compiles with them inside iOS, and packages the result.
From 0.10.1 it works in a Carryseed device, so a tweak can be written, built and installed
without the Mac's SDK. On a device with Irisin and tweaks set up:

1. In Irisin, install **Apelin** and **Apelin Tweak Development** (the templates and hooking
   headers) from OwnGoal's repository.
2. In Apelin, open Settings > Toolchains, tap **+** > **From Apple…** and pick a version.
   Command Line Tools 27.3 is a 355 MB download from Apple, with no Apple Account; a matching
   iOS SDK comes with it. Its seven steps end with self-tests of the compiler.
3. Tap **+** > **New Project** and choose **Objective-C Tweak**.
4. From the chat's **…** menu choose **Distribute…**, pick `rootless` or `roothide`, and tap
   **Build**. The package is written under
   `/var/mobile/Documents/wiki.qaq.apelin/Builds/`.
5. Install it like any package: with `dpkg -i` in the device, or pull it to the Mac and run
   `carryseed tweak install file=…`, which also restarts SpringBoard and says whether the
   tweak loaded.

Tried this way on an iPhone Duo with rootless packages: the toolchain installed, the template
built, and the tweak loaded in SpringBoard. Not tried: Apelin's agent writing the code (it
needs a model provider you sign in to), a RootHide device, Swift projects, and Apelin's Home
Screen widget (its extension runs since 0.10.5).

## From here: Modern Tweaks

[Modern Tweaks](https://mtweak.dev/) is where this goes next: short notes on how tweaks are
made for current iOS, a package source built in the open (add `https://mtweak.dev/repo/` in
Irisin or Sileo), and a directory of open-source tweaks. Its first tweak,
[Tumble](https://mtweak.dev/tweaks/tumble/), grew out of Crease and was made with the commands
on this page: five effects that move the Home Screen's icons with the device's tilt
(`carryseed tilt`) and, on an iPhone Duo, with the hinge. Carryseed is where a tweak is
developed and previewed; the package it becomes is published from that source, for
Carryseed devices and for jailbroken iPhones and iPads.

## What is different from a jailbroken iPhone

- Pointer authentication is not enforced and code signatures are not checked beyond being
  present, so a hook that works here can still fail on a device for those reasons.
- Apple's `debugserver` is not there. lldb joins a program through Carryseed's own server:
  `carryseed debug name=SpringBoard` ([how](app-development.md#debug-it-with-lldb)).
- A hook placed farther than 128 MB from its target relies on an exception ElleKit catches;
  hooks of system functions and Objective-C methods, the usual ones, do not.
- RootHide: `tweak setup` and loose tweaks are for rootless. With RootHide, install packages
  in the package manager.
- Apple Watch, Apple Vision Pro, Apple TV and HomeView have no packages, so no tweaks and no
  `exec sh=`: the packages are built for iOS. The other development commands (`push`, `pull`,
  `exec`, `log`, `crash`) work there, on Apple Watch since 0.12.3.
- On a device you develop on, SpringBoard's and apps' stderr and stdout go to files in the
  device instead of nowhere. Turn **Develop on this device** off for a device you do not
  develop on.
- On an iPhone Duo the raw accelerometer and gyro (`CMMotionManager`'s
  `startAccelerometerUpdates`, `startGyroUpdates`) give samples since 0.12.4.

## How it works

- The device's panel in the VM (`docker/web-panel.py`, `/api/dev/…`) takes the requests, only
  on a device started with Develop on, and only from the Mac itself. Files are written straight
  into iOS's root, with iOS's own links followed inside it.
- Programs are started by Carryseed's daemon in iOS (`guest/installer`), which is root there:
  the panel leaves a request only root can write, and the daemon runs it with a time limit and
  returns the output.
- Tweaks are loaded as before: `ikernel` adds ElleKit's injector to SpringBoard and to apps
  when they start ([Packages and tweaks](packages.md#how-it-works)).
- An iOS process is a Linux process in the VM, so the panel sees from the VM's process table
  when SpringBoard ends and starts and which dylibs each program has mapped: that is how
  `tweak install` knows "loaded" from "crashed", and `tweak list` where a tweak is loaded.
- With `--develop`, `ikernel` points the stderr and stdout of SpringBoard and apps, which
  launchd leaves at `/dev/null`, to a file per bundle under `/private/var/idroid/logs`.
- After the panel has taken a crashing tweak out, it leaves a mark that ends `ikernel`'s
  [safe mode](packages.md) at SpringBoard's next start, so tweaks load again without
  restarting iOS.
