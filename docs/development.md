# Development & Debugging

Running `ikernel`'s tests, its diagnostic options, the links to the host, and common pitfalls. For
the GPU see [gpu/README.md](../gpu/README.md).

## Common commands

```sh
scripts/build-guest.sh      # tests/guest -> build/guest (needs the iOS SDK)
scripts/run.sh --log missing /usr/local/bin/foundation   # run one guest program under ikernel
scripts/test-guest.sh       # run all self-checking guest and host tests
scripts/test-abi.sh         # compare ikernel's answers with XNU's (tests/abi/README.md)
scripts/sym.sh 0x18053efd8  # resolve a guest address in the firmware's shared cache
scripts/cache-sym.py 0x181c76ac0 0x1b25ed4cc  # nearest names and sections without .symbols (unslid, 24B156)
```

`scripts/build-hello.sh` makes an unencrypted app to try `carryseed install` with.

## Running tests

- **On the Mac:** the app's own build is the test bed. `CARRYSEED_KERNEL_ARGS` (ikernel's options,
  comma-separated) and the other variables in [tools/mac-panel/README.md](../tools/mac-panel/README.md)
  apply to a device's next start; `carryseed log`, `stacks` and `crash` read what happens.
- **On arm64 Linux (`IDROID_TARGET=local`):** `ikernel` is a static binary that needs only the
  Linux kernel (5.13 or later with PAuth, 4.19 or later without), so the guest tests run directly,
  as the CI does (`.github/workflows/test.yml`). The firmware lives in `work/local/root` (or
  `$IDROID_LOCAL_DIR/root`):

  ```sh
  scripts/build-fwprep.sh host
  build/host/fwprep install -firmware DIR -root work/local/root -ikernel build/android/ikernel
  IDROID_TARGET=local scripts/run.sh /usr/local/bin/foundation
  IDROID_TARGET=local scripts/test-guest.sh
  ```

  The NDK has no arm64 Linux host build and the guest tests need the iOS SDK, so
  `build/android/ikernel`, `build/guest/` and `build/host/locktest` are usually built on another
  machine and copied over; the scripts run them as they are. `run.sh` first ends the processes
  still running `work/local/ikernel` from an earlier run; nothing else of the user's is touched.
- `scripts/device.sh` still knows iDroid's two Android targets (`shell`, `app`), which nothing here
  uses.

## `ikernel` CLI options

Options accepted by `ikernel` (via `CARRYSEED_KERNEL_ARGS` or `scripts/run.sh`):

| Option | Effect |
| --- | --- |
| `--log trap,missing,load,vm,path,enter,caller,frames` | What to trace: every trap, unimplemented calls, loaded images, memory operations, path translation, trap entries, callers' stacks; `frames` logs once per second the display swaps shown and how long each waited |
| `--only PROG,…` | Trace only the named programs; given again, it adds to them (the Mac app splits `CARRYSEED_KERNEL_ARGS` at commas: `--only,locationd,--only,backboardd`) |
| `--guest-env K=V` | Add an environment variable to traced programs (`OS_ACTIVITY_DT_MODE=1` routes `os_log` to `stderr`) |
| `--probe ADDR[:HITS[:REG:OFF[:OFF2]]]` | Log registers (and optional memory dereference) when execution hits a guest address |
| `--probe-after N` | Delay `--probe` activation until `N` traps have elapsed |
| `--poke ADDR=INSN` | Patch a 32-bit instruction at a guest address |
| `--panel-port N` | TCP port for the panel link (`0` disables it) |
| `--scratch DIR` | Separate directory for this run's shared arena, allowing a guest run beside a booted system on the same root |
| `--gpu SOCKET`, `--gpu-not PROG`, `--gpu-only PROG`, `--gpu-record FILE` | Hardware rendering ([gpu/README.md](../gpu/README.md)): GPU host socket; programs excluded from GPU; the only programs given it; replay device answers from a record with no host |
| `--refresh HZ` | Panel refresh rate (default `60`): sets Core Animation's display beat for the boot, read from the argument once at startup. |

## Panel link & audio link (`tools/panel.py`)

**Panel link (port `27042`):** served by `backboardd` once it starts; connecting earlier waits for
the listener. The app holds it for a device it runs, so `tools/panel.py` is for a system started
with `docker compose`:

```sh
tools/panel.py swipe 0.5 0.995 0.5 0.3 shot home.png
```

In Docker, write one bundle identifier per line to the container's `/data/open-app.fifo`
to ask `idroid-installd` to open a built-in or installed app. Once the Home Screen is ready,
run `scripts/app-audit.py OUTDIR [NAME...]` to check all 49 Home Screen apps or just the
named apps and save screenshots, `report.md` and `report.json` in `OUTDIR`.
The line `-timezone` makes it post the time zone notifications, after the web panel's
`POST /api/timezone` (`{"zone": "Europe/Paris"}`) has pointed the guest's zone links at a zone
from the firmware's zone data and saved it in `/data/timezone` for the entrypoint.

**Audio link (port `27043`):** streams 16-bit stereo 48 kHz PCM from `/dev/idroid-audio`
whenever iOS plays sound:

```sh
tools/panel.py listen out.wav 10
```

## Data volume & shared cache updates

### Data volume (`scripts/prepare-data.sh`)

Run automatically by `run.sh`, `scripts/prepare-data.sh` invokes `fwprep data` to create or update the Data volume's restore leftovers
(directories, persona manifest, finished Setup Assistant, disabled missing-hardware daemons,
and the sparse APFS image at `/dev/disk0s1` formatted by the firmware's `newfs_apfs`).

By default `fwprep data` disables the lock screen via SpringBoard's `SBDontLockEver` managed
preference. Set `IDROID_LOCKSCREEN=1` in the environment to keep the lock screen enabled.

For CPU rendering, run `fwprep drawing -root DIR -accelerated=false` before boot to make
WebKit use bitmap backing stores. Docker runs this automatically. Before reusing the root
with a GPU host, run `fwprep drawing -root DIR -accelerated=true` to remove the override
from the guest's global preferences.

### Shared cache patches (`tools/fwprep/cache.go`)

`tools/fwprep` is the single source of truth for firmware preparation, in the VM
and in the host scripts. To add a new patch to the shared cache:

1. Add the patch entry to `codePatches` in `tools/fwprep/cache.go`.
2. Apply it incrementally to an already-prepared cache without re-unpacking the firmware:
   ```sh
   scripts/build-fwprep.sh host
   build/host/fwprep cache -patch-only work/cache/24B156
   ```
   On a device, point `-patch-only` at
   `root/private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld`.

### Testing the initial wallpaper on 24B156

With software compositing, PosterBoard asks CollectionsPoster for the device's
default wallpaper. With Metal it keeps the firmware's choice. This only affects
initial selection. Docker patches the cache at startup, but an existing poster
store keeps its selection even after a change of renderer.

To exercise initial selection on an existing Docker test volume, stop the guest
and move the poster store aside. This also sets aside custom Lock Screens and
their widget layouts. Keep the backup until you have checked the result.

```sh
docker compose build idroid
docker compose stop idroid
docker compose run --rm --no-deps --entrypoint sh idroid -ec '
  cd "/data/root/private/var/mobile/Library/Application Support"
  store=PRBPosterExtensionDataStore
  test ! -e "$store.before-wallpaper-test"
  mv "$store" "$store.before-wallpaper-test"
'
docker compose up -d idroid
```

After the Home Screen settles, capture it with `tools/panel.py key home shot x.png`
(set `IDROID_PANEL_PORT` to the mapped host port). To restore the old store, stop
the guest again, move the newly created store to a different unused name, and
move the backup back to `PRBPosterExtensionDataStore` before booting.

## Things that cost time (debugging pitfalls)

- **Guest backtraces via `kill -30`** (`carryseed stacks` sends it and reads the frames back): the signal, to the VM's PID of a guest
  process, dumps every guest thread's PC and stack frames to the log; resolve them
  with `scripts/sym.sh`. Note that it freezes the process for several seconds.
- **Guest `stderr` and `os_log`:** reach the log only when `--log trap` is enabled for the
  programs listed in `--only` (add `--guest-env OS_ACTIVITY_DT_MODE=1` for `os_log`).
- **`--only` withholds `--guest-env`:** programs it does not name get none of the `--guest-env`
  strings. On the Mac (`CARRYSEED_KERNEL_ARGS=--log,trap,--only,X`) that includes Core
  Animation's (docker/entrypoint.sh): without `CA_DISABLE_DETACHED=1` an iPhone Duo's display
  server gives a Metal layer a plane of its own, which stays black here.
- **Slow boots:** a slow boot is usually waiting on a daemon that hangs or crash-loops, not
  doing useful work. Check which processes keep restarting and look for watchdogs firing at
  10, 60, 240, and 300 seconds.
- **First boot of a new Data volume:** runs iOS migration for 49 system apps and takes
  several minutes.
- **`launchd` job cache:** this firmware's `launchd` loads jobs **only** from
  `/System/Library/xpc/launchd.plist`. A plist dropped into `LaunchDaemons` is ignored. To
  add a permanent iDroid daemon, use `fwprep job`.
- **Unsigned guest binaries:** `dyld` refuses unsigned code in the root; an ad hoc signature
  (`codesign -s -`) is enough.
