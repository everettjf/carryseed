# Firmware files and tools

Building Carryseed.app is in [vm.md](vm.md), and setting it up in the [user guide](user-guide.md).
This page is about the firmware on the development Mac: where the scripts look for it, and
`fwprep`'s commands.

`scripts/build.sh` builds `ikernel` on arm64 Linux, as the VM's image does, for the tests that run
outside the VM: `build/linux/ikernel` is static and runs on any arm64 Linux of the versions it needs.

## Host-side firmware files (`work/`)

Some host scripts expect the firmware (`iOS 27.2.1` / `24B156` for `iPhone14,7`) under the
git-ignored `work/` directory:

| Path | What | Used by |
| --- | --- | --- |
| `work/fw/24B156-iPhone14,7/…/dyld_shared_cache_arm64e*` | The shared cache as shipped in the IPSW | `scripts/sym.sh` |
| `work/cache/24B156/` | The prepared shared cache: `build/host/fwprep cache -from CACHE_DIR work/cache/24B156` (build host `fwprep` via `scripts/build-fwprep.sh`) | `fwprep cache -patch-only` |
| `work/fw/dt/d27ap.dtree` | The phone's device tree | `fwprep registry`, `fwprep install` |
| `work/rootfs/` | The unpacked root filesystem | looking at a file of the firmware |

### Inspecting IPSW images with `fwprep`

Use `scripts/build-fwprep.sh` for the host build. It and the Docker image use `tools/fwprep/with-apfs.sh` to apply `go-apfs.patch` to a temporary
copy of the module pinned in `go.mod`. This keeps the Go module cache intact.
Plain `go build` uses the upstream reader. To test the optimized reader locally,
run these commands in `tools/fwprep`.

```sh
./with-apfs.sh test ./...
./with-apfs.sh test -run '^TestReader' github.com/blacktop/go-apfs
```

`build/host/fwprep` (built by `scripts/build-fwprep.sh`) can inspect and unpack AEA
archives and APFS images directly on macOS ([`ipsw`](https://github.com/blacktop/ipsw) works
too):

```sh
build/host/fwprep ls IMAGE.aea [PATH]
build/host/fwprep extract IMAGE.aea DEST [PATH]
build/host/fwprep decrypt IMAGE.aea OUT
build/host/fwprep ota OTA.aea DIR [DEVICETREE]   # an over-the-air update (the Apple TV's)
```
