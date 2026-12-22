<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Environments on the Apple Vision Pro

**Status (0.10.36): the places open.** White Sands comes with the firmware; the others (Mount Hood
was tried) are downloaded from Apple when chosen. The Digital Crown sets how much of one surrounds
you, and windows float in it. The lights (Morning Light, the Seasons) tint the room around you,
and Carryseed has no picture of a room, so they show nothing.

It took six things, found one after another. This page keeps what each was, for the next model or
firmware that needs one of them.

## How an Environment opens

Three programs work together on a headset:

- **RealityLauncher** shows the Environments tab of the Home View. It asks SurfBoard's
  environment service (SurfBoardServices, `SFBSEnvironmentService`) for the installed
  environments and their state, and asks it to make one active.
- **RealityEnvironment** (`/Applications/RealityEnvironment.app`) loads the chosen environment's
  scene (`.reality` files, meshes and textures) and places it in the world.
- **backboardd** hosts the RealitySimulation render server, which draws all of visionOS's
  RealityKit content, environments included, on the GPU.

An environment's scene is a mobile asset (`com.apple.MobileAsset.SystemEnvironmentAsset`). The
firmware carries four of them, about 350 MB in all (Cinema, White Sands, Morning Light and Fall
Light); mobileassetd downloads the others.

## 1. Every environment was Unavailable

RealityEnvironment first asks `SFBSIsRunningOnPhysicalHardware()`, which decides by
`sysctl kern.hv_vmm_present`. In a virtual machine it offers only synthetic rooms this firmware
does not carry. ikernel answers 1 to visionOS's programs, and 0 to RealityEnvironment alone, as a
headset's XNU does (`kernel/bsd_sysctl.cpp`).

## 2. The scene was never anchored

RealitySimulation anchors the scene to a plane classified as floor, which world tracking finds on
a headset. Nothing tracks the world here, so a shared-cache patch (`visionCodePatches` in
`tools/fwprep/cache.go`) makes it a world anchor. The world's origin is the viewer's eyes, so the
anchor lies 1.5 m below it. At the origin itself the eyes are in the ground: the near dunes were
missing, as they were seen from behind.

## 3. The pipelines did not build

RealityKit's materials need tile pipelines, linked-function lists longer than one message, a
texture slot decided where a bool constant has no value, and a reflection that folds missing
constants as Metal does (reims-vgpu patches 0052 to 0055, in 0.10.32 and 0.10.33). CoreRE also turns
argument buffers off in a virtual machine; fwprep sets the default that allows them
(`com.apple.re.enableArgumentBuffersInVMs`), as the GPU is the Mac's own.

## 4. The GPU faulted with argument buffers on

5 to 20 page faults a boot, some boots none, and the screen black. RealityKit's vertex functions
fetch their vertices themselves (`EnableManualVertexFetch`) and call a format's function through a
visible function table. The bundle made a compute pipeline's handles and tables only, and
gpu-host, which stands in for the guest's kernel extension, had never taken the device's
`FUNCTION_POINTERS` feature, so none were made at all. The shader called through a null table.
Patch 0067 carries a render pipeline's.

What found it, after four rounds of guesses about lifetimes, residency and layouts:

- macOS keeps a report of each GPU fault, `/Library/Logs/DiagnosticReports/gpuEvent-gpu-host-*.ips`.
  Its fault address was 0, 64 or 640 every time: a null pointer, not a freed object.
- Metal's API validation (`MTL_DEBUG_LAYER=1`, `MTL_DEBUG_LAYER_ERROR_MODE=nslog`) then named it:
  "missing Visible Function Table binding at index 29 for vertexFormatFetchFunctions".

## 5. The meshes did not reach the render server

CoreRE hands a mesh from RealityEnvironment to backboardd through the DirectResource framework,
which puts a larger one in an IOSurface that each process makes a Metal buffer over. The device
answered nil to `newBufferWithIOSurface:`, as x86 Macs do. Patch 0068 makes one. Before that was
known, 0.10.32 turned the path off (`com.apple.re.EnableMeshPayload` false): the meshes then load,
and are never drawn. fwprep takes that value out again.

ikernel's `--probe` found the call: it logs the registers where a guest address runs.

## 6. The Digital Crown

SurfBoard's `SFBRealityDialObserver` opens a HID event system client for a built-in service of
usage page 0xFF0B, usage 1, and takes its scroll events' whole vertical steps. The registry has
that service, and Option with the Mac's scroll wheel sends to it. visionOS moves immersion by
0.375% a step (`RealityDialStep`), so a notch of the wheel is ten.

## What is left

- The breakthrough pipelines (`fsBreakthroughMeshDraw…ProgrammableBlending`), which draw people and
  objects through an environment, are refused by the Mac's Metal ("fragment shader color output
  does not have enough components for RGBA16Float").
- A buffer over an IOSurface is a copy the bundle keeps in step where the surface's pages are not
  used in place (`RgfxMemoryShadow.hpp`). A mesh is written once, so this costs little there.
