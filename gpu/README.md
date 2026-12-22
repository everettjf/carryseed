# Hardware rendering

iOS draws with Metal. Here Metal's commands are carried out by the Mac's own Metal, with
[reims-vgpu](https://github.com/steelbrain/reims-vgpu) (a paravirtual Metal device made for macOS
guests) doing both ends of it. How the pieces run in Carryseed.app is in
[docs/mac-gpu.md](../docs/mac-gpu.md), and why it is Metal and not Vulkan in
[docs/metal-backend-plan.md](../docs/metal-backend-plan.md).

```
iOS process                 ikernel, in the VM           gpu-host, a process of the Mac
  Metal                       the accelerator's            the device: libreims_vgpu.dylib
  reims-graphics.bundle  -->  user clients           -->   Metal's commands on the Mac's Metal,
  (the Metal driver)  IOKit   kernel/gpu.cpp        vsock  VideoToolbox, the display
```

- **The bundle** (`reims-graphics.bundle`) is reims-vgpu's guest Metal driver, built for iOS,
  watchOS, tvOS and visionOS and put into the root at `/System/Library/Extensions`. iOS's Metal
  loads it for the accelerator service ikernel's registry shows (`RgfxAccelerator`).
- **ikernel** carries the bundle's calls as they are (`kernel/gpu.cpp`, `gpu_link.h`) to the host
  over a socket (`--gpu SOCKET`), and maps the memory the host grants.
- **gpu-host** (`gpu/host`) holds the library's graphics device and does what the guest's kernel
  extension does on a Mac: the control ring, the region's blocks, contexts, shared events, and
  which of the device's features the guest takes. It also shows the frames, in layers the app's
  window hosts (`display_out_mac.mm`).

## What is where

| Path | What |
| --- | --- |
| `gpu/patches/` | this tree's changes to the two upstream sources, each against one commit, a series of patches for each, one change a patch |
| `gpu/sources.lock` | the upstream sources and the commit of each this tree is made against |
| `gpu/host/` | `gpu-host` and its display |
| `gpu/bundle/compat/` | what the SDKs lack for the bundle's build: a few headers, the link stub of the private IOGPU framework, and what watchOS's, tvOS's and visionOS's Metal do not export |
| `gpu/env.sh` | paths, sourced by the build |
| `scripts/gpu-sources.sh`, `scripts/build-gpu.sh`, `spikes/mac-gpu/build-gpu-host.sh` | the sources, the bundle, and the host |

The sources themselves are not in this repository: `scripts/gpu-sources.sh` clones them into
`work/src` (ignored) at the commits the patches are against and applies the patches. Work on them
there, in commits; `scripts/gpu-sources.sh save` writes the commits back to `gpu/patches`, which is
what gets committed ([The patches](#the-patches)). `metal2vulkan` is a build dependency of the
library's Vulkan side, which the Mac's host does not use.

## Finding out what happens

- `~/Library/Logs/Carryseed/<UUID>/gpu-host.log` is the host's log.
- Metal's own validation names most mistakes. `gpu-host` inherits the app's environment, so start
  the app with `MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog` (add
  `MTL_DEBUG_LAYER_WARNING_MODE=ignore`): a draw that lacks a binding is named with its function
  and index. `MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1` reports what the
  shaders read. The layer refuses a few heaps Metal takes without it.
- A GPU fault leaves `/Library/Logs/DiagnosticReports/gpuEvent-gpu-host-*.ips` with the address
  read: a small one is a null pointer, so something was not bound, not an object freed too early.
- The library's tests: `cargo test -p reims-vgpu-metal` and, for the decoder,
  `cargo test -p reims-vgpu --features reims-vgpu-video/testkit --lib graphics`; the bundle's:
  `make test` in `guest/bundle` (its last program is x86-64). Tests named `on_vulkan` need a
  Vulkan loader.

## The patches

`gpu/patches/NAME/` is this tree's changes to one upstream source as a series:
`NNNN-subject.patch`, each one change with its reason (`git format-patch`'s, applied in order by
`git am`). In `work/src/NAME` the series is the branch `idroid`: the pinned commit, then what
`prepare.sh` does to it where there is one, then a commit for each patch.
`refs/idroid/base` names the commit the series starts after.

```sh
scripts/gpu-sources.sh          # says whether each working copy matches its patches; applies them
                                # anew where they or the pin changed and the copy holds no work
scripts/gpu-sources.sh save     # the working copy's commits -> gpu/patches/NAME (commit those)
```

- **A new change** is a new commit on `idroid`, its message saying what and why, with a
  `Signed-off-by:` and an `Upstream-Status:` line (below). Then `save`.
- **A change to an existing patch** goes into that patch's commit:
  `git commit --fixup=<its commit>`, then `git rebase -i --autosquash refs/idroid/base`. Then
  `save`; only the patches that changed are written again.
- **A newer upstream commit:** change the source's line in `gpu/sources.lock` and run
  `scripts/gpu-sources.sh`. It fetches
  the commit, prepares it and applies the series three-way. Where a patch no longer applies,
  `git am` stops at that patch with the conflict in the files: resolve it, `git am --continue`,
  and `save` once the series is through. A patch upstream has taken whole is left out, and the
  script says so: `save` then drops it from `gpu/patches`.
- **A patch sent upstream:** each patch's message ends with `Upstream-Status:` `Pending` (not
  sent), `Submitted <url>`, or `Inappropriate [why]` (iDroid's alone, as the first of
  `reims-vgpu`'s). Once upstream has it, delete the patch and move the pin past it.

The patches of a source apply in order, and a later one may build on an earlier one's lines:
`iDroid:` in a message names the commit of this repository (and its pull request) the change came
with. What `save` writes does not depend on whose git writes it, so a patch's file changes only
where its commit does.

`scripts/test-gpu-patches.sh` checks the series as commits, in working copies of its own
(`build/gpu-patches`): that they apply and read as a `save` would write them, and that each commit
compiles by itself (`cargo check` of metal2vulkan's translator and runtime and of reims-vgpu's
Vulkan and graphics crates, on a Linux host). The `GPU patches` workflow runs it where the
patches, the pins or these scripts change.

## Licenses

reims-vgpu and metal2vulkan are their authors', each under the GNU GPL version 2 or later
or the GNU LGPL version 3 or later, at the user's choice. The patches here are changes to
them and carry their licenses. `gpu-host` includes reims-vgpu's wire and kext headers and
links its library.

Turnip is Mesa's, under the MIT license; libadrenotools and its linkernsbypass are Billy Laws',
under the BSD 2-clause license. Neither is in this repository: `scripts/gpu-sources.sh` fetches
them, and `scripts/build-apk.sh` adds their licenses to the package's notices
(`build/gpu/driver/LICENSES.txt`).
