<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Developing apps

Since 0.14 one command takes an app from its Xcode project to a device's screen: it builds the
project, installs the app, opens it, and says what it printed and whether it crashed, with the
line of your source where it did.

```sh
cd ~/Projects/MyApp
carryseed app run
```

```json
{
  "bundle" : "dev.example.myapp",
  "installed" : true,
  "log" : [ "2026-12-24 08:31:09.092 MyApp[198:3020] [ui] ready" ],
  "ok" : true
}
```

It is the system Apple ships, not the Simulator's: the real SpringBoard, iOS's own apps beside
yours, the device build of your app (`arm64`, the iPhone SDK). No cable, no Apple Account and no
provisioning profile.

## What you need

- Xcode on this Mac.
- A device that runs in Carryseed, and **Let agents control devices** on in **Settings > Agents**.
- To read what the app prints: **Develop on this device** on in that device's
  **Settings > General**, and the device started since. Without it the app still installs and opens.

No project yet? `carryseed app new name=Hello` makes a folder with a small SwiftUI app and a
`build.sh`, no Xcode project needed; `carryseed app run dir=Hello` runs it.

## Run it

`carryseed app run` looks in the folder it runs in, or in `dir=FOLDER`, for a workspace, a project
or a `build.sh`, and builds for the system the device runs: iOS, watchOS, tvOS or visionOS.

| Option | What it does |
| --- | --- |
| `device=NAME` | Which device, where several run |
| `scheme=NAME` | Which scheme; without it, the one named as the project, else the first that builds an app for the device |
| `project=FILE` | Which `.xcodeproj` or `.xcworkspace`, where the folder has several |
| `configuration=Release` | Another configuration than Debug |
| `seconds=N` | How long to watch the app before answering (2) |
| `follow=true` | Do not answer: go on printing what the app prints, until Control-C |

A build that fails prints the compiler's errors, and nothing is installed. The build is kept in
`~/Library/Caches/Carryseed/Builds`, apart from Xcode's own, so the next one is quick. An app
installed again keeps its data; `carryseed uninstall bundle=BUNDLE` removes both.

`carryseed app build` makes the `.ipa` alone, with no device: `for=ios` (or `watchos`, `tvos`,
`visionos`) and `file=MyApp.ipa` say what and where.

## See what it prints

```sh
carryseed log bundle=dev.example.myapp follow=true
```

`print`, `NSLog` and `Logger` (`os_log`), as they come; `match=TEXT` keeps the lines with that text.
Without `follow=true` it answers once with the last lines, and `previous=true` reads the run before.
On devices started with 0.14 or later the lines appear at once; before, `print` came late and
`Logger` not at all.

## When it crashes

`app run` says so, and names the frames in your code, your frameworks' too:

```text
libswiftCore.dylib: Swift/ContiguousArrayBuffer.swift:695: Fatal error: Index out of range
Thread 0 crashed:
...
5   crash() (in Kit) (Kit.swift:2)
6   closure #1 in ContentView.body.getter (in MyApp) (ContentView.swift:17)
```

A crash later on is in `carryseed crash list` and `crash show`
([reading one](tweak-development.md#reading-a-crash-report)), and `carryseed stacks bundle=BUNDLE`
shows where an app that hangs is.

## Have your agent do it

A coding agent with [the skill](agents.md) runs this loop by itself: change the code, `app run`,
look at the screen with `carryseed screen`, tap through the app, read the log, change it again. Ask,
in your project's folder:

> Run this app on the iPhone Duo in Carryseed, and check that its list still fits when the phone unfolds.

A [snapshot](user-guide.md#snapshots) keeps the device as it is before a test, and brings it back
after one.

## What is different from an iPhone

- **Signing.** Xcode builds the app unsigned, and `carryseed` signs it ad hoc on this Mac with the
  entitlements each target asks for. App Groups, the keychain and app extensions work. What a server of
  Apple's has to agree to does not: push notifications, iCloud, In-App Purchase, Sign in with Apple.
- **Previews' helper library** is left out of the build (`ENABLE_DEBUG_DYLIB=NO`).
- **Hardware** is the Mac's: see [Known issues](https://github.com/everettjf/carryseed/blob/main/KNOWN-ISSUES.md)
  for the camera, motion, location and Wi-Fi. Speed is the Mac's too: measure on a phone.
- There is no debugger yet.
