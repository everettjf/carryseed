---
title: "Carryseed 0.6 to 0.8: six devices, AI agents, a folding iPhone, and disks where you want them"
slug: agents-duo-and-disks
authors: [everett]
tags: [release, agents]
date: 2026-12-18T09:00:00Z
---

<!-- SPDX-License-Identifier: GPL-3.0-or-later -->

Since [0.5](./2026-12-16-roothide-on-carryseed.md) Carryseed has gone from one iPhone in a window
to six models side by side, an AI agent that can operate them while you watch, an iPhone Duo that
folds, and devices whose disks live on whichever volume you choose. This post walks through 0.6,
0.7 and 0.8, up to 0.8.13.

<!-- truncate -->

## Six models, side by side (0.6)

**File > New Device** lists the models Carryseed runs. Each is the unmodified firmware Apple
ships for that device, downloaded from Apple on its first start:

| Model | System | Notes |
| --- | --- | --- |
| iPhone 14 | iOS 27.2.1 | Any Apple silicon Mac. Camera, rotation, Sileo and tweaks. |
| iPhone 18 Pro | iOS 27.2.1 | Needs a newer Mac. Camera. |
| iPhone Duo | iOS 27.2.1 | Needs a newer Mac. Folds and unfolds. |
| iPad mini | iPadOS 27.2.1 | 6th generation. Camera, landscape. |
| iPad Air | iPadOS 27.2.1 | 11-inch (M4). Camera, landscape. |
| Apple Watch Series 9 | watchOS 27.2 | 41 mm. |

Every device has its own disk, apps and settings, runs in its own window, and several run at
once. **Duplicate** makes a second one from a device you have without downloading iOS again.
Since 0.8.3 the list is kept to these six, which are the ones tried before each release.

## An AI agent operates iOS (0.7 and 0.8)

A program you run on the Mac, such as Claude Code, can look at a device's screen and use it: open
an app, find a setting, fill in a form, try your own app after a build.

[![An AI agent operates iOS: from the agent through the carryseed command to the device, and how you stay in charge](/diagrams/agent-control.svg)](pathname:///diagrams/agent-control.svg)

0.7 added the two ways in. The `carryseed` command is inside the app (and on your path with
Homebrew), and `carryseed mcp` is the same thing as an MCP server:

```sh
carryseed skill install     # teach your agent the command
carryseed devices           # what is there, what is running
carryseed start device="iPhone"
carryseed screen            # a picture, the text on it and where each piece is
```

An agent does not guess at pixels. `screen` returns the picture together with the text on it and
where each piece is, read on the Mac by macOS's own text recognition, so it can tap a row by its
name. Each picture has a frame number, and an action can name the frame it was decided on: if the
screen around the target has changed since, nothing is done and the agent is told to look again.

0.8 is about you staying in charge:

- **You see it.** The device's window shows a ring where the agent taps and a bar that names each
  action ("Agent: Tap “General”").
- **You can stop it.** **Stop** on that bar, or Command-period, refuses every action until you
  click **Resume**.
- **You are asked first** before an action that may pay, send, post, delete or reset. **Don't
  Allow** is the default, and no answer in two minutes counts as no.
- **Some apps are kept from it.** Passwords and Wallet to begin with; you choose the list.
- **Your touch comes first.** While you click or type in the window, the agent's action waits.

It is off until you turn it on in **Settings > Agents**, with one switch for looking and one for
acting. The limits are in [Agents](/docs/agents/): Carryseed judges an action by the words on the
control, not by what the app will really do, so keep an eye on an agent where a tap can cost money.

## A phone that folds (0.8.5 to 0.8.11)

The iPhone Duo has two screens and a hinge, and iOS decides which screen it draws on from the
hinge's angle. Carryseed tells iOS the angle and shows what iOS then does.

[![The iPhone Duo's hinge: shut under 30 degrees, part open from 30 to 149, flat from 150](/diagrams/duo-hinge.svg)](pathname:///diagrams/duo-hinge.svg)

- **0.8.5** The Duo unfolds: **Device > Unfold** (⌥⌘F) or the fold button, and iOS moves to the
  inner screen with its wide layouts.
- **0.8.6** The camera works on the Duo (folded) and the iPhone 18 Pro.
- **0.8.7** A **Hinge** slider holds the phone anywhere from shut to flat, and the window swings
  open and shut about the crease instead of jumping between two sizes.
- **0.8.11** No more black flashes part open. Between shut and flat, iOS keeps switching the
  screen it is *not* using on for about a second and off again, and draws it black each time.
  Carryseed took each of those for the screen in use, so the window went black in turns with
  the picture. It now stays on the screen it shows until iOS switches that one off.

Agents get the same hinge: `carryseed unfold`, `carryseed fold`, `carryseed hinge angle=120`.

What is left: unfolding shows black for a moment between the two screens (iOS fades the outer one
out before it draws the inner one), and Camera's preview is black on the inner screen.

## The iPads' camera, and an M1 fix (0.8.8, 0.8.9)

- **0.8.8** Camera on the iPad mini and iPad Air: preview, photos, video, both lenses, from the
  Mac's camera or a movie file.
- **0.8.9** A device's window stayed black on some M1 Macs. A contributor
  [found the cause](https://github.com/everettjf/carryseed/pull/10): those Macs' Metal does not
  let a GPU address be pinned as high as Carryseed asked. It now asks the Mac first and uses a
  lower range where it has to.
- **0.8.10** **File > Devices** opens the device list, and a device that was running when you
  quit starts again by itself when you open Carryseed.

## Disks where you want them (0.8.12 and 0.8.13)

A device's disk holds iOS and everything in it: tens of gigabytes each. It no longer has to be
on the startup disk.

[![Where a device's disk is: settings on this Mac, the disk there or in a folder you choose](/diagrams/device-storage.svg)](pathname:///diagrams/device-storage.svg)

- **0.8.12** **New Device** has a **Location**: Carryseed's own folder, or a folder you choose,
  on an external disk for example. The volume has to be APFS. While that disk is away the device
  stays in the list as "Storage not connected" and waits; nothing is made at its path meanwhile.
- **0.8.13** **Move…** takes a device you already have to another place, or back. On one volume
  that is a rename. To another volume the disk is copied with a progress bar and **Cancel**, and
  the device stays as it was until the copy is whole, so a move that stops part way loses
  nothing.

The disk is a sparse file: 64 GiB long, holding only what iOS has written. The copy goes through
it by its runs of data and leaves the holes as holes, so a device with 8 GB in it moves 8 GB.

## Update

Carryseed tells you when a newer version is out (**Carryseed > Check for Updates…**) and does not
install it. With Homebrew:

```sh
brew update
brew upgrade --cask everettjf/tap/carryseed
```

Or replace the app with the one from the
[latest release](https://github.com/everettjf/carryseed/releases/latest). Your devices are not
touched.

What does not work yet is in [Known issues](/docs/known-issues/), with what was tried and what
was not.
