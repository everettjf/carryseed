# Known issues

## Carryseed on the Mac

Carryseed draws iOS with Metal on the Mac's GPU (since 0.2.1 the only way; there is no CPU
renderer any more). Since 0.3.0 iOS's Metal calls run on the Mac's Metal directly; before, they
were translated to Vulkan and back to Metal (metal2vulkan and KosmicKrisp). Since 0.3.1 that is
the only path: the Vulkan one and its libraries are gone from the app. Every app below was opened
again on 0.4.0: all 49 open, none crashes, and none takes the Home Screen down (before 0.2.9,
opening Contacts restarted iOS).

**Works** (opens to its normal first screen; what needs an account, a SIM or hardware says so):
App Store (browsing; no Apple Account), Books, Calculator, Calendar, Camera (photos from the Mac's camera or a movie; see below),
Clock, Compass (heading from Settings > Device), Contacts, FaceTime (asks for an Apple Account), Feedback, Files, Find My (asks to
sign in), Fitness, Freeform, Games (opens; its service needs an account), Health, Home, Journal, Magnifier (no camera), Mail (add an account),
Maps, Messages, Music, News, Notes, Passwords, Phone, Photos, Podcasts, Preview, Reminders, Remote (needs
Wi-Fi), Safari, Settings, Shortcuts, Stocks, Tips, Translate, TV, Voice Memos, Wallet, Watch,
Weather (no forecasts; see below), iTunes Store.

**Partly**: Field Test (no SIM); Continuity and Xcode Previews (they serve a Mac or Xcode and show an
empty screen on their own).

**Weather shows no forecasts.** It opens and draws its sky, but the app and its widget say
"Weather Unavailable": every request to Apple's weather service is signed with FairPlay ("Mescal"),
which needs the phone's own hardware, and Carryseed does not imitate it. (Before 0.2.2, opening it
restarted the Home Screen: iOS's display server could not build its screen blend into a wide-color
two-plane surface.)

Measure and Apple Vision Pro open; Measure has no camera depth to measure with.

**Apps you install** (unencrypted `.ipa`): Aidoku, Delta, UTM Remote and ScriptWidget open and
work (checked on 0.2.4). On 0.2.9 these open to their first screen: WeChat, QQ, Weibo,
Xiaohongshu, X, Reddit, Obsidian, Goodnotes, Runestone, One Markdown, Remoboard, the game
Foxwick and World Clock. Flutter apps work (Weibo and World Clock are built with it).
App extensions work: widgets from installed apps appear in the widget gallery and on the Home
Screen (Weibo's, for one), and an app shares its App Group container and keychain access group
with its extensions. They keep the entitlements of a signed `.ipa`; an unsigned one gets only
its own keychain access group, so it has no App Group. Before 0.2.9,
QQ crashed at launch (the strings iOS puts above a new process's stack were laid out unlike
XNU's), Goodnotes stopped at launch (`os_proc_available_memory()` failed), and a slow GPU
reply could freeze the web panel and every other link to iOS for minutes. OpenGL ES works since
0.2.3 (before it, an app that makes an `EAGLContext`, such as Delta, crashed at launch). Before
0.2.4, a web view could now and then stay black (seen in ScriptWidget's code editor): the process
drawing it had failed to reach the Mac's GPU.

Also known:

- Camera: preview and photos come from the Mac's camera or a movie (Settings > Device > Camera),
  one 1280 × 720 picture for the front and back cameras. Recordings are encoded by the Mac and
  play in Photos (since 0.3.1; before, the camera service often took iOS's software encoder,
  which crashed, and nothing was saved).
- Little motion: iOS sees a phone held still, tilted up a little. Compass follows the heading set
  in Settings > Device. Since 0.6.0 Device > Rotate Left / Right turns it to landscape, and apps
  with a landscape layout turn with it; the Home Screen stays upright, as on this iPhone. There is
  no shake (shake to undo).
- Since 0.6.0 apps in the background are closed when memory runs low, as on an iPhone: an app
  you go back to may start again. Before, every app opened stayed in memory, and after a few
  dozen Safari could no longer load pages.
- Wi-Fi shows as off in Settings, and apps that ask the Wi-Fi service itself (Remote) say to
  turn it on: no Wi-Fi chip is emulated, so its daemon does not run. The network works (it is
  the Mac's), and apps that ask which kind of network they are on are told Wi-Fi.
- The small map in the "Allow … to use your location?" prompt stays black, with only the blue
  location dot on it. The map itself is drawn (on the GPU, correctly); the prompt then copies
  that picture on the CPU (VTPixelTransferSession) and shows the copy, and the copy comes out
  black. (0.6.1 fixed one cause, map tiles of a 4:4:4 RGB kind the Mac's GPU refused.)
- Maps' Satellite view is dark, with only the labels: its imagery tiles are HEVC pictures of
  kinds (monochrome, and Main Still Picture) the Mac's hardware decoder is not asked to decode,
  and iOS has no software HEVC decoder to fall back on.
- Before 0.6.2, when iOS restarted its location service (it does under memory pressure), iOS
  lost the position the Mac app gives it until the next start of iOS; the location prompt's
  map then had no dot. Since 0.6.2 the position is given again to each new location service.
- Before 0.6.1 Fitness stayed black at launch: it waited on Health's store and its own
  content service, which Carryseed had turned off. Health uses the same store.
- Since 0.6.3 you can run several iPhones at once (Window > Devices). A duplicated iPhone
  has the same serial number and identifiers as the one it was copied from. Each running
  iPhone takes its own memory (its setting, 8 GB on a Mac with 16 GB or more, plus 2 GB for
  graphics), so two at the default settings need about 20 GB.
- An Apple Watch (since 0.6.4) runs on its own: it is not paired with an iPhone, so apps that
  need the phone (Messages, Phone, syncing) have nothing to talk to, and it has no heart,
  motion or wrist sensors. Its screen is composited on the CPU (its apps still draw on the
  GPU), as upstream iDroid does; with the compositor on the GPU the face never shows.
- An iPhone Duo (since 0.6.6) runs folded, on its outer screen only: the inner screen, the
  hinge and the fold postures are not emulated, so iOS never unfolds. It has no camera (its
  firmware's capture profile does not match the iPhone 14's lenses the camera relay offers).
  From 0.6.6 to 0.8.1 its Home Screen's icons and pages, the Lock Screen's swipe and iOS's own
  questions ("Allow … to use your location?") took no touch, while apps and widgets did: with
  no hinge to read, iOS took neither screen for the one in use and kept a window of its own
  over the outer one. Fixed in 0.8.2: iOS is told the phone is closed. A device set up
  before gets the fix the next time it starts.
- An iPad is an iPad mini (6th generation, since 0.6.7) or an iPad Air 11-inch (M4, since 0.6.11),
  Wi-Fi only. Sileo and tweaks are for the iPhone 14.
- An agent (since 0.7, [docs/agents.md](docs/agents.md)): what it types in a language other than
  plain English is pasted, which replaces what was on iOS's pasteboard (since 0.8; before, such
  text could not be typed), and on Apple Watch only plain English text can be typed. Carryseed
  asks you before an agent's action that looks risky (since 0.8) by the words on the control and
  by what the agent says of it: a control without a label, or with an unusual one, is not
  recognized. Tried on an iPhone 14, an iPad Air and an iPhone Duo (0.8.1): a watch was not.
  Text on the screen is read by macOS's text recognition: Chinese, Japanese and English read
  well, also mixed in one line (since 0.7.1); a line that mixes Korean with another script, and
  single letters such as keyboard keys, are often misread.
- While iOS asks a question of its own ("Allow “Maps” to use your location?"), the Home button
  and the swipe up from the bottom edge do nothing until it is answered, on an iPhone and an iPad alike
  (not compared with a real device): tap one of its buttons. (Until 0.8.2 this was listed as an iPad taking no input while Maps is
  in front: it was Maps's location question, which the taps had missed.)
- The iPads have no camera (since 0.6.11): Camera opens with a black preview, and its capture
  service crashes and restarts in the background. From 0.6.7 to 0.6.10 opening Camera on the
  iPad mini sent it back to the Lock Screen: one of iPadOS's camera shaders crashes the Mac's
  Metal compiler, and that took iOS's display server down with it. Until that shader is handled
  the camera service gets no GPU on an iPad. The iPhone 14's camera is not affected.
- The iPhone 18 Pro (since 0.6.10) and iPhone Duo need a Mac whose processor has the
  instructions their iOS is built with (the CSSC and PAuth_LR extensions); on other Macs New
  Device shows them as unavailable. They have no camera and no Sileo: Sileo opens on the iPhone
  18 Pro, but loading a tweak there is not verified. On these models the search service crashes
  repeatedly during the first start (not on later ones), which does not get in the way.
- Since 0.8.3 the iPhone 14 Plus and iPhone 18 Pro Max (both added in 0.6.10) are no longer
  offered in New Device, to keep the list to models that are tried before each release: iPhone
  14, iPhone 18 Pro, iPhone Duo, iPad mini, iPad Air and Apple Watch Series 9. A device of
  either model that you already have keeps starting, as it is: fixes are no longer tried on it
  (on the iPhone 18 Pro Max the GPS service crashes about fifteen times at each start and then
  stays down).
- Before 0.6.9 a non-English keyboard froze after a few letters (Russian at the third) until iOS
  was restarted, and a system app deleted from the Home Screen (TV, for one) came back at the next
  start. Both are fixed in 0.6.9, with other fixes taken from upstream iDroid. On its first start
  with 0.6.9 a device moves its removable system apps once, to where iOS can delete them.
- There is no GPS: iOS gets its position from the Mac app (this Mac's location, or one you
  type in Settings > Device), as a simulated location. It does not move unless the Mac does.
- No Apple Account sign-in: App Store purchases, iCloud, FaceTime and iMessage do not work.
- Encrypted App Store apps do not run; install unencrypted `.ipa` files. Since 0.2.9 Carryseed
  says so and does not install them.

The rest of this file is iDroid's, about its Android app.

Read this before reporting. Please don't open a new issue for what is listed here; if you have
something new about one, add it with your logs to the issue named.

## First boot stuck (v0.1)

On v0.1, a boot that stays on the Apple logo or "Starting iOS for the first time" has three known
causes, all fixed in [v0.2](https://github.com/tiann/iDroid/releases/tag/v0.2):

- on Adreno GPUs, backboardd aborted with `Metal failed to build render pipeline` (`luma_boost_lph`,
  which needs `VK_EXT_attachment_feedback_loop_layout`): #2;
- the first boot of a new system waited for a daemon v0.1 had removed: #43;
- iconservicesagent crashed, so the Home Screen had no icons: #6.

**Uninstall v0.1 first**, then install the latest release and let it download and prepare the
firmware again: a system v0.1 prepared does not get the fixes.

## Fixed in v0.5

Seen on v0.4 and fixed in [v0.5](https://github.com/tiann/iDroid/releases/tag/v0.5), which installs
over it and keeps the iOS system; these need no new issue:

- **Safari's page stays black or white, or freezes after its first frame**, while Safari's own bar
  still answers: `com.apple.WebKit.GPU` aborted on a `TwoPlaneBlend` pipeline the GPU host refused
  (#113, #294). #152 draws those blends in the shader.
- **The boot stays on the Apple logo**, every Control widget trapping: #342, fixed by #356.
- **The screen freezes a second after the Home Screen shows** on the Adreno 740, with the phone
  getting hot: #367, fixed by #396.
- **No sound from music, videos or ringtones**: #491.
- **An IPA whose `Info.plist` is an XML property list is refused** as having no bundle identifier:
  #208, fixed by #336.
- **Flutter apps open to a black screen**: #341.

The rest of what v0.5 fixed and brought (haptics, the motion sensors, Home from Android's Back) is
in [its notes](https://github.com/tiann/iDroid/releases/tag/v0.5).

Still open in v0.5 and on `main`:

- **iOS shows Wi-Fi off and no cellular service.** iOS reaches the Internet through Android's
  connection whatever these show (#96): try a page in Safari. iOS has no cellular modem; showing
  Android's Wi-Fi in iOS is #235.
- **No network in some apps, or in all of iOS**: #210.
- **Photos draws a photo black at full size** (its thumbnail draws): #193.
- **A large Unity game (星布谷地, `PetitPlanet`) opens, shows its notice and logs in, then cannot
  download its data.** Its download is libcurl's `getaddrinfo()`, which #210 breaks; the game's own
  `Player.log` says `error=No Internet Connection` for its first API call, and the JIGUANG SDK it
  ships repeats `DNS request failed`. Login itself works because it goes through Network.framework.
  While the game is up its UI runs at about 10 fps (the completion wait, #671), and `audiomxd`
  asserts `waveform is not loaded` when the game asks for its audio.
- **Android's navigation gestures get in the way of iOS's** swipe up from the bottom and its
  swipes down from the top: #87. For the Home Screen, v0.5 takes a Back gesture from the right
  edge of the screen, or the Back button. A swipe an iOS app takes from the right edge itself
  (Safari's forward) does not reach it for that.

## How long it takes

On the test phone (Adreno 840), preparing the firmware takes about two minutes after the download,
and the first boot reaches the Home Screen in about 40 seconds; later boots take under a minute. A
first boot still short of the Home Screen after several minutes is stuck, not loading: report it
with the logs.

## What a device needs

The first-run guide checks these; a device with a red item cannot run iDroid for now, and needs
no issue.

| Requirement | Notes |
| --- | --- |
| LSE atomics | Older cores such as Cortex-A73/A53 (the Snapdragon 685's) lack them and **will not be supported**: iOS has about a million of these instructions, and doing them in software would make it too slow (#17). |
| Linux 5.13 or later, or a 5.10 kernel with the PAC key-control prctl backported (e.g. Android 5.10 GKI). Linux 4.19+ where the processor has no PAuth | Only a system update from the maker can bring a newer kernel; an app cannot (#33). |
| 6 GB of memory for iOS, 8 GB recommended | The guide lets you continue with less. Support for 4 GB is experimental. Enable memory expansion if available. Android may stop iOS when memory runs low. |
| 50 GB of free storage | |

Processors without `paca`/`pacg` (such as the Dimensity 9500): #68 removed that requirement in
[v0.3](https://github.com/tiann/iDroid/releases/tag/v0.3) (#20).

## GPU

Android 10 uses CPU rendering. The GPU host and its Vulkan library need Android 11 or
later, independent of the Linux kernel version.

**Blank pages in Safari and other WebKit views.** CPU rendering needs
`WebKitDebugAcceleratedDrawingEnabled` set to boolean `false` in the guest's global
preferences. Docker sets it before boot. The Android app's CPU rendering path
(`Kernel.java` and `GuestFiles.java`) does not yet set it.

| GPU | State |
| --- | --- |
| Adreno | Mostly supported: the test phone has an Adreno 840, and the first-boot problem on the 750, 825, 829 and 830 is fixed in v0.2. The Adreno 740 (Snapdragon 8 Gen 2), whose Qualcomm driver is below the floor, draws through Mesa's Turnip, which the package carries ([docs/gpu/adreno-740-turnip.md](docs/gpu/adreno-740-turnip.md)). Some models fail the GPU check (the Snapdragon 7 Gen 4's, #61). |
| Mali | GPU rendering has been tested on Mali-G715 (Pixel 9a and Pixel 9 Pro XL), Mali-G2 Ultra NX (Dimensity 9600 Pro), Mali-G925-Immortalis (Xiaomi 15S Pro), and Mali-G615 MC6 (motorola edge 60 pro, driver r44p1; with the main-branch floor and camera patches the GPU draws and runs without `ERROR_DEVICE_LOST`, #28). Drivers without `VK_EXT_robustness2::nullDescriptor` use guarded texture accesses (#103, #541). `logicOp` and `dualSrcBlend` are optional too: a driver without them is above the floor where it meets the rest of it, and only a pipeline that asks for another logic operation, or whose fragment function declares a second colour output (`[[color(0), index(1)]]`), whether or not a blend reads it, is refused (#28). On Mali-G615 the missing `dualSrcBlend` refuses backboardd's `fixed_frag_lph_cph` pipeline, which restarts iOS when an app is killed from the guest's multitasking view (#472). |
| PowerVR | Supported on the C-Series (driver 26.1, tested on the Pixel 11 Pro XL) and the D-Series (DXT-48-1536 MC1, driver 26.1, tested on the Pixel 10 Pro, [docs/gpu/powervr.md](docs/gpu/powervr.md)): `shaderOutputViewportIndex` is optional (#21) and `BGRA8Unorm` storage goes through an RGBA8 view (#121). A screen opened for the first time can still stall while the driver compiles its pipelines; the pipeline cache (#22) spares the next time. Tracked in #16. |

One PowerVR D-Series limitation is known and accepted (#663): a shader that takes a derivative
(or an implicit texture LOD) of a color it fetched from the framebuffer can draw a wrong pixel
along a triangle's edge. Such a device reports `shaderTileImageReadFromHelperInvocation` false,
so the on-chip tile read (`VK_EXT_shader_tile_image`) returns Vulkan's *poison* in an edge's
helper lane, where the slower sampled path would read the correct texel. A plain
`[[color(n)]]` fetch that does not feed a derivative is unaffected; the fault needs that
narrow shader shape and a triangle edge in the same pixel.

That is the case when the guide's "Graphics" item says the GPU cannot draw for iOS. To ask for a
GPU, give its tracking issue a 👍 or write in
[Discussions](https://github.com/tiann/iDroid/discussions/categories/ideas), rather than opening
an issue.

## The signing key

The project's signing key stays private: any APK signed with it installs as an update over the
official app. Sign your own builds with your own key and package name
([TRADEMARKS.md](TRADEMARKS.md)); the official app's logs need no rebuild (#57).

## How to report

Long-press iDroid's icon → **Settings** → **Share logs**, after the problem and before opening the
app again (each boot overwrites the log), and attach the ZIP file to a
[bug report](https://github.com/tiann/iDroid/issues/new/choose). A report without logs is closed
after a week.
