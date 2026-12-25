<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# One list for every device

```sh
tests/devices/build.sh            # Xcode's SDKs: a small app and a program for each system
tests/devices/check.py            # every device that runs; or check.py "iPhone Duo" "Apple TV"
```

`check.py` does the same things on each running device through the `carryseed` command: opens an
app of the system's own, installs one, presses, types and pastes in it, reads its log, turns the
device, moves a file, runs a program, watches a folder for changes, turns Wi-Fi off and on, leaves
its network and joins it again, puts files into the app's Documents, Files and Photos and takes them
back, starts the app for a debugger, takes the app off, refuses an app of another system, shuts
the device down and starts it again, and looks for crashes meanwhile. The devices need **Develop on this device**, and Carryseed
**Let agents control devices** (it asks before it uninstalls, unless told never to).

Run it on all models before a release. Then the devices people have: make an iPhone 14 and one
other model with an earlier release (its zip, opened with a home folder of its own:
`CFFIXED_USER_HOME`), install an app and push a file, and start them with the new build. The app
and the file must be there, and the device must start a second time. An iPhone 14 is the one to
take, because it alone has the defaults for an identity (#32).

 **A device is expected to do all of it.** What a system
has no way to do is in `NONE` in the script, with the reason; "not tried" is not one. An iPhone
Duo could not install apps until 0.12.2, and four other models until 0.12.3, only because a table
said so.
