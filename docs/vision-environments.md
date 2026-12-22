<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Environments on the Apple Vision Pro

**Status (2026-12-21, 0.10.34): not working, mostly solved.** In Carryseed, choosing an
Environment (White Sands, Mount Hood, the Seasons lights, Cinema and the others) does nothing.
An investigation on a test device found four blockers in a row. 0.10.32 ships the fixes for the
second and third (a simulated floor, meshes that load) and the GPU work the fourth needed first
(tile pipelines, large pipelines, a bool constant's texture slot). What is left of the fourth is
that CoreRE turns argument buffers off in a virtual machine, and RealityKit's materials do not
build without them; turned on, the GPU faults (below). The first blocker's fix (environments
counted Ready) is kept out of the release until they draw: a black room, which without the
Digital Crown cannot be left by lowering immersion, is worse than an Environment that does not
open. It is on the branch `wip/vision-environments-2` with the Crown work.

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

**Fix (on `wip/vision-environments-2`, not in a release):** ikernel answers 0 to RealityEnvironment alone, as a headset's XNU does
(`kernel/bsd_sysctl.cpp`). With it, the four environments the firmware carries are Ready, the
others show the download mark, and the launcher's tap works: the first time, visionOS asks to
turn the Digital Crown to adjust immersion, then makes the environment active.

## 2. The scene is never anchored (solved, in 0.10.32)

RealityEnvironment then fails every request for the scene's transform with "The specified scene
is not anchored" (`ERROR_SCENE_NOT_ANCHORED`). RealitySimulation gives the environment scene's
top-level entity an anchoring descriptor for a horizontal plane classified as floor. On a headset
world tracking finds the floor and resolves the anchor. Here nothing tracks the world: `arkitd`
is off, because it waits forever for a camera calibration that never comes and holds up
backboardd (`tools/fwprep/launchd.go`). So no floor is found and the entity is never anchored.
The feature flag `SurfBoardFeatures/NoEnvironmentRecenterAfterTrackingLoss` was tried too. It
changes how the system portal is anchored, not the environment scene.

**Fix (0.10.32):** a shared-cache patch in fwprep (`visionCodePatches` in
`tools/fwprep/cache.go`, with a refresh for roots prepared before it). It makes that descriptor a
world anchor at the origin with the identity transform, the kind of anchor RealitySimulation's
own world-anchored entities use. The viewer is then at the scene's origin, as on a found floor.
After it, the error is gone and RealityEnvironment logs that it updates the transform to identity.

## 3. Meshes do not load (worked around, in 0.10.32)

RealityEnvironment then loads the scene, but every mesh fails with "Failed to create runtime
data for mesh asset". CoreRE builds a mesh's runtime data through its mesh payload path, which
here returns nothing. The cause is not found yet. Turning that path off with the user default
`com.apple.re.EnableMeshPayload` = false in RealityEnvironment's domain gets around it: every
asset loads, and RealityEnvironment logs "Finished loading asset true" and "Active environment
changed to Wolf" (White Sands). Whether the payload path fails because of the GPU path (item 4)
or something else is to be found. Since 0.10.32 fwprep sets that default on an Apple Vision Pro's
Data volume when it has none (`defaultVisionMeshPayload` in `tools/fwprep/cache.go`).

## 4. The environment is drawn black (open; three of four gaps closed in 0.10.32)

**What 0.10.32 closed** (patches 0052 to 0054 in `gpu/patches/reims-vgpu`):

- Tile pipelines are carried over the wire (`RGFX_CMD_TILE_RENDER_PIPELINE_CREATE`) and made
  on the Mac's own Metal; a tile dispatch is refused unless a tile pipeline is bound.
- The "did not fit the ring" creates were pipelines whose lists of linked functions were too
  large for one message. Those lists now go ahead as linked-function sets
  (`RGFX_CMD_LINKED_SET_CREATE`), chained and cached by content, and the create names the set.
- `textureBentNormal`'s slot: a `bool` function constant given no value now counts as false,
  as Metal takes it, so the slot is decided; the bundle refused the function before. Since the
  host is the Mac's Metal, the bundle should not refuse what Metal takes.

**What is still open:** RealityKit's materials then fail with "argument encoder not supported
on this platform". CoreRE checks `kern.hv_vmm_present` and turns argument buffers off in a
virtual machine unless the user default `com.apple.re.enableArgumentBuffersInVMs` is set. Set
(in the global domain, on a test device), the materials build, but RealitySimulation logs
"Failed to find reflection for buffer instanceCount" and the GPU faults
(`kIOGPUCommandBufferCallbackErrorPageFault`): the render server restarts and the screen goes
black. So the argument buffer path, as RealityKit uses it, is the next thing to make work over
the wire; the default is not set in a release. Last, the breakthrough pipelines
(`fsBreakthroughMeshDraw…ProgrammableBlending`) are refused by the Mac's Metal itself
("fragment shader color output does not have enough components for RGBA16Float"); they draw
people and objects through an environment, which matter less.

**What was found first** (before 0.10.32):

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

**What 0.10.33 found** (with the user default set on a test device, and patch 0055):

- **Reflection of materials.** RealityKit gives most of its material constants no value (5 of
  `realitykit::vsGeometryModifier`'s 71). `textureCustom`'s index there sums bools, two of them
  unset, so the bundle answered no reflection of `vsGeometryModifier` and `fsSurfacePbr` at all.
  Metal computes such an index as LLVM folds the module's initialisers with the missing constant
  read as undef (a comparison with it is as if equal, a zext of it is 0). Patch 0055 does the
  same; against Metal over every function of CoreRE's library, with most bools unset, no
  reflection differs, members and offsets of every struct included.
- **"Failed to find reflection for buffer instanceCount"** is not a reflection the bundle gets
  wrong. It follows `vsManualInstancing`, whose reflection lists `instanceCount` (buffer 3)
  exactly as Metal's does, every property alike. CoreRE asks no pipeline reflection; it reads
  each function's (`reflectionWithOptions:`) into tables of its own and looks the name up there.
  Why the lookup fails is not found.
- **What CoreRE does with argument buffers on.** It places its resources in heaps, calls
  `useHeaps:` (two heaps each time) and no `useResource:` or residency set, and writes buffers'
  `gpuAddress` into its argument buffers, through an encoder's `setBuffer:` and directly. It
  puts no texture in them. Every address it reads is the host's: no buffer answers 0, and every
  heap lies at the address the guest picked.
- **The fault** is intermittent: one boot in about four draws without it, though the screen
  stays black. Metal's per-encoder error status (on the host) puts it in a render encoder
  drawing RealityKit materials (`IgnoreDepthMaterial`, `DepthBypassMaterial`,
  `OcclusionMaterial`, `TransparentUnlitMaterialDefinition` and unlabelled ones). That it comes
  and goes points at a lifetime or at the failed lookup above leaving a buffer unbound, more than
  at a layout.

**Ruled out since** (host-side tracing, not kept): about three boots in four fault, some
twenty times each, and the rest not at all, with nothing changed between them, so one boot
proves little either way. Not the cause: a heap or a heap's buffer at another address than the
guest picked (none); an object destroyed while a command buffer still on the GPU uses it
(holding every destroy 200 ms longer changes nothing, and no make is refused for an address
still in use); a pointer in an argument buffer outside the heaps made resident (none); the
host's copy of an argument buffer differing from the guest's (the same, word for word); Metal's
shader validation (reports nothing). The faulting encoder draws RealityKit's material pipelines;
`vsGeometryModifier` reads its mesh's streams through a table of pointers in a vertex buffer,
which is right in both copies at the draws seen.

**A second look (agy, 2026-12-21)** proposed three causes; each was tried on three boots, and
none is it. Making every live buffer and heap of the context resident at each render encoder
(`useResources:`/`useHeaps:`): the page faults stay. A no-copy buffer over pages made unpinned
at another address: no buffer over pages is made at all. A slab range zeroed or taken again
while the GPU still reads it: with no range ever given back, the faults stay (42 to 46 a boot).

**A third look (codex, 2026-12-21)** suspected bytes the GPU reads changing after the host
encodes the draw. The mesh stream table and the indices do change some 30 ms after a draw
(the next frame's writes), but drawing from copies of both made at encode time leaves the faults
(34 in a boot). The largest index each draw reads is inside its vertex count (4222 of 24192
indices for the geometry modifier). Untried: a Metal GPU capture of a faulting frame on the
host, to see which access faults.

**What 0.10.34 fixed, and this fault is not** (Maps' satellite view found them): an array of
pointers or textures in an argument buffer kept only its first element, as Metal reflects its
stride as 0 (patch 0062); a pass's imageblock length and tile size did not reach the host, and an
encoder answered 0 for its tile size (0061); and what a residency set holds was not made resident
(0063). With all three, three boots with the default set still fault (5, 11 and 10 page faults in
the first half minute) and the screen stays black.

## Other gaps found on the way

- **The Digital Crown.** On an Apple Vision Pro the Mac's scroll wheel is sent as a scroll event,
  not as the Crown, so immersion cannot be turned up or down from the Mac. SurfBoard's immersion
  service (`SFBSImmersionService`: `applyDialStep:timestamp:completion:`,
  `setAbsoluteImmersionLevel:completion:`) is what the Crown drives. The investigation set
  immersion through it with a test program. A prototype on `wip/vision-environments-2` sends
  the scroll wheel as a consumer-control scroll, which is how a watch's crown reaches its
  system; visionOS's immersion did not change with it. On a headset SurfBoard reads the Crown
  as its own dial events (`SFBRealityDialEvent`), so the Crown needs that path found and
  carried, which is next.
- **Downloads.** The environments the firmware does not carry need mobileassetd to download them.
  It reaches Apple's servers, but its logs show errors on the way (Network delegation "Invalid
  Bundle ID", signature check warnings). Downloading one has not been tried.

## Next steps

1. Argument buffers: find why CoreRE's lookup of `instanceCount` fails (its bindless table,
   `Failed to find reflection for buffer %s`), and which draw of the faulting encoder reads an
   unmapped address (host-side: one debug group per draw, or the draws bisected).
2. The Digital Crown as SurfBoard's dial events, then the scroll wheel mapped to it.
3. With both, count environments Ready (the branch's `kern.hv_vmm_present` answer) and release.
4. Try a download, and why the mesh payload path fails.

Every change to the bundle is a patch in `gpu/patches/reims-vgpu` and needs the other models
(iPhone, iPad, Apple Watch, Apple TV) checked for regressions, as they share it.
