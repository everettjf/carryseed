<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Environments on the Apple Vision Pro

**Status (2026-12-20, after 0.10.31): not working, partly solved.** In Carryseed, choosing an
Environment (White Sands, Mount Hood, the Seasons lights, Cinema and the others) does nothing.
An investigation on a test device found four blockers in a row. The first two are solved in a
prototype; the third has a workaround. The fourth is in the GPU path and is still open: with
it, the Environment opens but is drawn black. None of the prototype is in a release, because a
black room is worse than an Environment that does not open. This note keeps what was found, so
the work can go on from here.

## How an Environment opens

Three programs work together on a headset:

- **RealityLauncher** shows the Environments tab of the Home View. It asks SurfBoard's
  environment service (SurfBoardServices, `SFBSEnvironmentService`) for the installed
  environments and their state, and asks it to make one active.
- **RealityEnvironment** (`/Applications/RealityEnvironment.app`) loads the chosen
  environment's scene (`.reality` files, meshes and textures) and places it in the world.
- **backboardd** hosts the RealitySimulation render server, which draws all of visionOS's
  RealityKit content, environments included, on the GPU.

An environment's scene is a mobile asset (`com.apple.MobileAsset.SystemEnvironmentAsset`). The
firmware carries four of them, about 350 MB in all (Cinema, White Sands, Morning Light and Fall
Light); mobileassetd downloads the others from Apple when one is chosen. Each has a state: 0
Ready, 1 Download Required, 2 Update Available, 3 Unavailable, 4 Generation Failed.

## 1. Every environment is Unavailable (solved in the prototype)

Before anything else, RealityEnvironment reports every environment as Unavailable (state 3),
even the four the firmware carries, so the launcher's tap does nothing. Its scene asset's state
first asks `SFBSIsRunningOnPhysicalHardware()`. That function is true on a headset and false in
Apple's own virtual machines, and it decides by `sysctl kern.hv_vmm_present`: 0 means physical
hardware. ikernel answers 1 to every visionOS program (since pull request #14, which brought the
Apple Vision Pro). In a virtual machine RealityEnvironment offers only the synthetic rooms meant
for development, which this firmware does not carry, and counts every real environment
Unavailable.

**Fix (prototype):** ikernel answers 0 to RealityEnvironment alone, as a headset's XNU does
(`kernel/bsd_sysctl.cpp`). With it, the four environments the firmware carries are Ready, the
others show the download mark, and the launcher's tap works: the first time, visionOS asks to
turn the Digital Crown to adjust immersion, then makes the environment active.

## 2. The scene is never anchored (solved in the prototype)

RealityEnvironment then fails every request for the scene's transform with "The specified scene
is not anchored" (`ERROR_SCENE_NOT_ANCHORED`). RealitySimulation gives the environment scene's
top-level entity an anchoring descriptor for a horizontal plane classified as floor. On a headset
world tracking finds the floor and resolves the anchor. Here nothing tracks the world: `arkitd`
is off, because it waits forever for a camera calibration that never comes and holds up
backboardd (`tools/fwprep/launchd.go`). So no floor is found and the entity is never anchored.
The feature flag `SurfBoardFeatures/NoEnvironmentRecenterAfterTrackingLoss` was tried too. It
changes how the system portal is anchored, not the environment scene.

**Fix (prototype):** a shared-cache patch in fwprep (`visionCodePatches` in
`tools/fwprep/cache.go`, with a refresh for roots prepared before it). It makes that descriptor a
world anchor at the origin with the identity transform, the kind of anchor RealitySimulation's
own world-anchored entities use. The viewer is then at the scene's origin, as on a found floor.
After it, the error is gone and RealityEnvironment logs that it updates the transform to identity.

## 3. Meshes do not load (workaround)

RealityEnvironment then loads the scene, but every mesh fails with "Failed to create runtime
data for mesh asset". CoreRE builds a mesh's runtime data through its mesh payload path, which
here returns nothing. The cause is not found yet. Turning that path off with the user default
`com.apple.re.EnableMeshPayload` = false in RealityEnvironment's domain gets around it: every
asset loads, and RealityEnvironment logs "Finished loading asset true" and "Active environment
changed to Wolf" (White Sands). Whether the payload path fails because of the GPU path (item 4)
or something else is to be found.

## 4. The environment is drawn black (open)

With 1 to 3 in place, the environment is active and immersion is set, but the screen is black:
even the pointer is gone at full immersion. RealitySimulation in backboardd cannot build the
pipelines it draws environments with. Its log shows three gaps in reims-vgpu's guest Metal
driver (`reims-graphics.bundle`):

- **Tile pipelines.** `newRenderPipelineStateWithTileDescriptor:` is not supported ("tile
  pipelines (no tile pipeline create on the wire)"): the bundle has no message to create one on
  the host. On the Mac the host runs the Mac's own Metal, which has tile pipelines, so this needs
  the call carried over the wire and made on the host. It does not need a new implementation in
  Vulkan. The 0.3 work rebuilt every pipeline a boot and twelve apps make and saw no tile
  functions, so this path has never been exercised.
- **Render pipelines that are not posted.** `makeRenderPipelineState` fails with "render
  pipeline: create did not fit the ring" (six times on one open). The bundle gives this error
  whenever the create was not posted. Whether the create is too large for the ring or a function
  it names was refused (the next item) is not measured yet.
- **A texture's slot left undecided.** RealityKit's `realitykit::fsSurfacePbr` and
  `realitykit::vsGeometryModifier` are refused: "texture argument textureBentNormal has invalid
  location". That texture's slot is computed from a sum of the material's feature constants
  (`kEnableTangentMap` and others). In 15 of 17 makes, RealityKit sets the constant that turns
  the bent normal map on but leaves `kEnableTangentMap` unset. The bundle then refuses the
  function, as it models Metal refusing a location that its constant values do not decide. That
  model was measured on simpler shaders. Whether Apple's Metal refuses this case too is not
  checked yet. If it does not, the bundle is stricter than Metal here.

The launcher's hover highlight on an environment's tile is drawn as magenta stripes, which is
RealityKit's sign for a material that did not build ("Pipeline for technique
SurfaceShaderTransparent failed compilation"). It is likely the same gaps.

## Other gaps found on the way

- **The Digital Crown.** On an Apple Vision Pro the Mac's scroll wheel is sent as a scroll event,
  not as the Crown, so immersion cannot be turned up or down from the Mac. SurfBoard's immersion
  service (`SFBSImmersionService`: `applyDialStep:timestamp:completion:`,
  `setAbsoluteImmersionLevel:completion:`) is what the Crown drives. The investigation set
  immersion through it with a test program.
- **Downloads.** The environments the firmware does not carry need mobileassetd to download them.
  It reaches Apple's servers, but its logs show errors on the way (Network delegation "Invalid
  Bundle ID", signature check warnings). Downloading one has not been tried.

## Next steps

In order, cheapest first:

1. Carry tile pipeline creation over the wire to the Mac's Metal, or first see whether RealityKit
   takes a path without tile pipelines when the device does not offer them.
2. Make the same `realitykit::fsSurfacePbr` function with the same constant values on the Mac's
   own Metal (macOS's RealityKit has these shaders). If Metal accepts it, relax the bundle's
   location check to match.
3. Find out what the "did not fit the ring" creates are, and why the mesh payload path fails.
4. Map the scroll wheel to the Digital Crown on an Apple Vision Pro, and try a download.

Every change to the bundle is a patch in `gpu/patches/reims-vgpu` and needs the other models
(iPhone, iPad, Apple Watch, Apple TV) checked for regressions, as they share it.
