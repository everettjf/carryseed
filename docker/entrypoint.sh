#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

DATA="${IDROID_DATA:-/data}"
DEVICE="${IDROID_DEVICE:-iPhone14,7}"
FW_DIR="$DATA/firmware"
ROOT_DIR="$DATA/root"
PANEL_PORT="${IDROID_PANEL_PORT:-27042}"
WEB_PORT="${IDROID_WEB_PORT:-8080}"
REFRESH="${IDROID_REFRESH:-60}"

export IDROID_SETUP_STATUS="${IDROID_SETUP_STATUS:-$DATA/setup.json}"
mkdir -p "$FW_DIR"

setup_stage() {
  local tmp="${IDROID_SETUP_STATUS}.tmp.$$"
  printf '{"stage":"%s","device":"%s","firstRun":%s}\n' "$1" "$DEVICE" "$FIRST_RUN" > "$tmp" &&
    mv "$tmp" "$IDROID_SETUP_STATUS"
}

wait_dhcp() {
  if [ -n "${IDROID_DHCP_WAIT:-}" ] && [ ! -e "$IDROID_DHCP_WAIT" ]; then
    local i=0
    while [ ! -e "$IDROID_DHCP_WAIT" ] && [ "$i" -lt 200 ]; do
      sleep 0.01
      i=$((i + 1))
    done
  fi
}

copy_if_changed() {
  local src="$1" dst="$2" mode="$3"
  if [ ! -f "$dst" ] || ! cmp -s "$src" "$dst"; then
    cp -f "$src" "$dst"
    chmod "$mode" "$dst"
  fi
}

# Fast warm-boot check: if the rootfs was already prepared by this exact VM image build
# (matching fwprep, devices.json, guest helpers, GPU bundle, camera provider, and DEVICE)
# and no package change was requested, reuse the cached model metadata and skip redundant
# idempotent fwprep/python3 refreshes (~350 ms faster warm boot).
STAMP_FILE="$DATA/.warm-boot-stamp"
STAMP_KEY="v2|${DEVICE}|$(stat -c '%Y:%s' \
  /usr/local/bin/fwprep \
  /opt/idroid/devices.json \
  /opt/idroid/guest/idroid-dns \
  /opt/idroid/guest/idroid-installd \
  /opt/idroid/guest/ISP.mediacapture \
  /opt/idroid/guest/gpu/reims-graphics.bundle/reims-graphics \
  /opt/idroid/guest/gpu/reims-graphics.bundle/Info.plist 2>/dev/null | tr '\n' ',')"
WARM_FAST=false
if [ -f "$ROOT_DIR/.system-volume" ] && [ -f "$ROOT_DIR/private/var/.data-volume" ] && \
   [ -z "${IDROID_PACKAGES:-}" ] && [ -f "$STAMP_FILE" ]; then
  STAMP_LINE=""
  {
    IFS= read -r STAMP_LINE || true
    IFS= read -r S_FAMILY || true
    IFS= read -r S_PACKAGES || true
    IFS= read -r S_EXCLAVE || true
  } < "$STAMP_FILE"
  if [ "$STAMP_LINE" = "$STAMP_KEY" ] && [ -n "$S_FAMILY" ] && \
     { [ -z "$S_EXCLAVE" ] || [ -d "$ROOT_DIR/private/preboot/Cryptexes/ExclaveOS/System/ExclaveKit" ]; }; then
    MODEL_FAMILY="$S_FAMILY"
    MODEL_PACKAGES="$S_PACKAGES"
    MODEL_EXCLAVE="$S_EXCLAVE"
    WARM_FAST=true
  fi
fi

# What the model table says of the device (tools/fwprep/devices.json, by devices.py): its
# family, whether it takes packages, and its firmware's ExclaveOS image where it has one.
if ! "$WARM_FAST"; then
  if ! MODEL="$(python3 -I /opt/idroid/docker/devices.py shell "$DEVICE")"; then
    echo "Unknown device $DEVICE" >&2
    exit 1
  fi
  eval "$MODEL"
fi

WATCH=false
if [ "$MODEL_FAMILY" = watch ]; then
  WATCH=true
  # Adapted from upstream tiann/iDroid 8122616. Avoid Nightstand until plugged in.
  export IDROID_BATTERY_CHARGING="${IDROID_BATTERY_CHARGING:-false}"
fi

# Only the original iPhone uses ikernel's default identity. The iPad serial comes from padFills.
if [ -f "$ROOT_DIR/.system-volume" ]; then
  identity="$ROOT_DIR/System/Library/Caches/idroid/identity"
  installed=iPhone14,7
  if [ -f "$identity" ]; then installed="$(sed -n 's/^machine=//p' "$identity")"; fi
  if [ "$installed" != "$DEVICE" ]; then
    echo "Disk contains $installed, expected $DEVICE" >&2
    exit 1
  fi
fi

FIRST_RUN=false

if [ ! -f "$ROOT_DIR/.system-volume" ] || [ ! -f "$ROOT_DIR/private/var/.data-volume" ]; then
  FIRST_RUN=true
  setup_stage download
else
  setup_stage boot
fi

if [ "$WEB_PORT" != "0" ]; then
  python3 /opt/idroid/docker/web-panel.py \
    --battery-socket "$DATA/battery.sock" --battery-state "$DATA/battery.json" \
    --panel-host 127.0.0.1 \
    --panel-port "$PANEL_PORT" \
    --listen-host 0.0.0.0 \
    --listen-port "$WEB_PORT" &
fi

if [ "$FIRST_RUN" = true ]; then
  wait_dhcp
  echo "[idroid] rootfs not initialized in $ROOT_DIR (device=$DEVICE)"
  LOCAL_IPSW="$(find "$FW_DIR" -maxdepth 1 -name '*.ipsw' | head -n 1 || true)"
  KEEP_FLAG=()
  if [ "${IDROID_KEEP_FIRMWARE:-0}" = "1" ]; then
    KEEP_FLAG=(-keep)
  fi
  if [ -n "$LOCAL_IPSW" ]; then
    echo "[idroid] installing from local IPSW: $LOCAL_IPSW"
    setup_stage prepare
    fwprep install -local-ipsw -firmware "$FW_DIR" -root "$ROOT_DIR" -ikernel /usr/local/bin/ikernel -device "$DEVICE" "${KEEP_FLAG[@]}" < "$LOCAL_IPSW"
  else
    python3 /opt/idroid/docker/fetch-firmware.py --device "$DEVICE" --out "$FW_DIR"
    echo "[idroid] preparing $DEVICE rootfs with fwprep install..."
    setup_stage prepare
    fwprep install -firmware "$FW_DIR" -root "$ROOT_DIR" -ikernel /usr/local/bin/ikernel -device "$DEVICE" "${KEEP_FLAG[@]}"
  fi
elif [ -n "$MODEL_EXCLAVE" ] && [ ! -d "$ROOT_DIR/private/preboot/Cryptexes/ExclaveOS/System/ExclaveKit" ]; then
  wait_dhcp
  # Earlier Duo installs omitted the ExclaveOS volume containing SILManager's manifests.
  # Only its generation's firmwares have an Ap,ExclaveOS member in the model table.
  LOCAL_IPSW="$(find "$FW_DIR" -maxdepth 1 -name '*.ipsw' | head -n 1 || true)"
  repair=(fwprep install -exclave-only -firmware "$FW_DIR" -root "$ROOT_DIR" -device "$DEVICE")
  if [ -n "$LOCAL_IPSW" ]; then
    "${repair[@]}" -local-ipsw < "$LOCAL_IPSW"
  else
    if [ ! -f "$FW_DIR/$MODEL_EXCLAVE" ]; then
      python3 /opt/idroid/docker/fetch-firmware.py --device "$DEVICE" --out "$FW_DIR" --member "$MODEL_EXCLAVE"
    fi
    if [ "${IDROID_KEEP_FIRMWARE:-0}" = "1" ]; then repair+=(-keep); fi
    "${repair[@]}"
  fi
fi

# What idroid-installd says of this boot (the Home Screen is up, the app in front, a paste's
# result) starts unsaid: the last boot's would be taken for this one's.
rm -f "$ROOT_DIR/private/var/idroid/home-ready" "$ROOT_DIR/private/var/idroid/front-app" \
  "$ROOT_DIR/private/var/idroid/paste-text" "$ROOT_DIR/private/var/idroid/paste-result"

PROVIDER=/opt/idroid/guest/ISP.mediacapture
GPU_DIR=/opt/idroid/guest/gpu
# Adapted from upstream tiann/iDroid 4d6d72d.
if "$WATCH"; then GPU_DIR="$GPU_DIR/watch"; fi
BUNDLE="$ROOT_DIR/System/Library/Extensions/reims-graphics.bundle"
if [ -z "${IDROID_GPU_HOST:-}" ] || [ ! -d "$GPU_DIR/reims-graphics.bundle" ]; then
  echo "No GPU host (IDROID_GPU_HOST) or Metal bundle ($GPU_DIR); Carryseed needs the Mac's GPU" >&2
  exit 1
fi
# Only CA_DISABLE_PRECOMPILED_PIPELINES=1 is needed on native Mac Metal (iOS firmware's
# precompiled binary archives target iPhone AGX ISA; Carryseed's host MTLBinaryArchive
# caches Mac-native compiled pipelines instead). RenderBox GPU, compute blur, backdrop
# compute, compressed CG images, and async Core Animation run natively on Apple Silicon Metal.
GPU_ARGS=(--gpu "$IDROID_GPU_HOST" --guest-env CA_DISABLE_PRECOMPILED_PIPELINES=1)
if "$WATCH"; then GPU_ARGS+=(--gpu-not backboardd); fi

if "$WARM_FAST"; then
  if ! "$WATCH" && [ -f "$PROVIDER" ]; then
    python3 -I /opt/idroid/docker/camera-relay.py "$DATA/camera.sock" 27046 &
  fi
else
  # Refresh existing iOS cryptexes too. Already applied code patches are skipped.
  CACHE_DIR="$ROOT_DIR/private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld"
  if ! "$WATCH" && { [ -f "$CACHE_DIR/dyld_shared_cache_arm64e" ] || [ -f "$CACHE_DIR/dyld_shared_cache_arm64e_x1" ]; }; then
    fwprep cache -patch-only "$CACHE_DIR"
  fi

  # The IOKit registry of this fwprep: made again when an older one made it (new services,
  # such as the motion coprocessor's compass), before the camera's services join it.
  fwprep registry -root "$ROOT_DIR" || echo "fwprep registry failed; booting with the registry as it is" >&2

  # WebKit draws pages on the GPU, as the firmware does (an older root may have bitmaps set).
  fwprep drawing -root "$ROOT_DIR" -accelerated=true

  # These helpers and the HAL driver target iPhoneOS. fwprep skips their jobs on watchOS.
  if ! "$WATCH" && [ -f /opt/idroid/guest/idroid-dns ]; then
    mkdir -p "$ROOT_DIR/usr/libexec"
    copy_if_changed /opt/idroid/guest/idroid-dns "$ROOT_DIR/usr/libexec/idroid-dns" 755
  fi

  if ! "$WATCH" && [ -f /opt/idroid/guest/idroid-installd ]; then
    mkdir -p "$ROOT_DIR/usr/libexec"
    copy_if_changed /opt/idroid/guest/idroid-installd "$ROOT_DIR/usr/libexec/idroid-installd" 755
  fi

  if "$MODEL_PACKAGES" && [ -f /opt/idroid/guest/idroid-pkgclient ]; then
    mkdir -p "$ROOT_DIR/usr/libexec"
    copy_if_changed /opt/idroid/guest/idroid-pkgclient "$ROOT_DIR/usr/libexec/idroid-pkgclient" 755
  fi

  # Before fwprep jb, so a rootless boot can copy it into /var/jb/usr/lib.
  if "$MODEL_PACKAGES" && [ -f /opt/idroid/guest/libroot.dylib ]; then
    mkdir -p "$ROOT_DIR/usr/libexec"
    copy_if_changed /opt/idroid/guest/libroot.dylib "$ROOT_DIR/usr/libexec/libroot.dylib" 755
  fi

  if ! "$WATCH" && [ -f /opt/idroid/guest/iDroidAudio.driver/iDroidAudio ] && [ -f /opt/idroid/guest/iDroidAudio.driver/Info.plist ]; then
    HAL_DIR="$ROOT_DIR/Library/Audio/Plug-Ins/HAL/iDroidAudio.driver"
    mkdir -p "$HAL_DIR"
    copy_if_changed /opt/idroid/guest/iDroidAudio.driver/iDroidAudio "$HAL_DIR/iDroidAudio" 755
    copy_if_changed /opt/idroid/guest/iDroidAudio.driver/Info.plist "$HAL_DIR/Info.plist" 644
  fi

  if ! "$WATCH" && [ -f "$PROVIDER" ]; then
    cat > "$DATA/camera-capabilities.json" <<'JSON'
{
  "Back Camera": {"Width": 1280, "Height": 720, "PixelSize": 1.4, "FocalLength": 5.1, "LensFNumber": 1.6,
                  "HasAutoFocus": false},
  "Front Camera": {"Width": 1280, "Height": 720, "PixelSize": 1.0, "FocalLength": 2.7, "LensFNumber": 1.9,
                   "HasAutoFocus": false}
}
JSON
    if fwprep camera "$ROOT_DIR" "$PROVIDER" "$DATA/camera-capabilities.json"; then
      python3 -I /opt/idroid/docker/camera-relay.py "$DATA/camera.sock" 27046 &
    else
      echo "fwprep camera failed; booting without the camera" >&2
    fi
  fi

  if [ ! -f "$BUNDLE/reims-graphics" ] || ! cmp -s "$GPU_DIR/reims-graphics.bundle/reims-graphics" "$BUNDLE/reims-graphics" || \
     ! cmp -s "$GPU_DIR/reims-graphics.bundle/Info.plist" "$BUNDLE/Info.plist"; then
    rm -rf "$BUNDLE"
    cp -R "$GPU_DIR/reims-graphics.bundle" "$BUNDLE"
  fi

  # Refresh launchd overrides and re-prune outdated roots even without guest helpers.
  fwprep job -root "$ROOT_DIR" >/dev/null || echo "fwprep job failed; booting with the jobs as they are" >&2

  printf '%s\n%s\n%s\n%s\n' "$STAMP_KEY" "$MODEL_FAMILY" "$MODEL_PACKAGES" "$MODEL_EXCLAVE" > "${STAMP_FILE}.tmp.$$" &&
    mv "${STAMP_FILE}.tmp.$$" "$STAMP_FILE"
fi

# The guest's time zone: the one the Mac app last reported (POST /api/timezone, saved in
# /data/timezone), else IDROID_TIMEZONE. A fresh Data volume has UTC.
ZONE="$(cat "$DATA/timezone" 2>/dev/null || true)"
ZONE="${ZONE:-${IDROID_TIMEZONE:-}}"
TZ_LOC_STAMP="$DATA/.tz-loc-stamp"
TZ_LOC_KEY="${ZONE}|${ROOT_DIR}"
GUEST_SETTINGS=""
if [ -f "$TZ_LOC_STAMP" ] && [ "$(cat "$TZ_LOC_STAMP" 2>/dev/null || true)" = "$TZ_LOC_KEY" ] && \
   [ -f "$ROOT_DIR/private/var/mobile/Library/Preferences/com.apple.locationd.plist" ]; then
  :
else
  # And Location Services on, unless switched off in Settings: the Mac app gives the phone the Mac's
  # position (POST /api/location, docker/web-panel.py). Both in one Python, beside the steps below;
  # iOS starts once it is done.
  python3 -c 'import importlib.util, pathlib, sys
s = importlib.util.spec_from_file_location("web_panel", "/opt/idroid/docker/web-panel.py")
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
zone, root, stamp, key = sys.argv[1:]
ok = True
if zone:
    try:
        m.set_time_zone(zone)
    except Exception as e:
        ok = False
        print(f"time zone {zone} not applied: {e}", file=sys.stderr)
try:
    m.enable_location_services(pathlib.Path(root))
except Exception as e:
    ok = False
    print(f"Location Services not turned on: {e}", file=sys.stderr)
if ok:
    pathlib.Path(stamp).write_text(key)' "$ZONE" "$ROOT_DIR" "$TZ_LOC_STAMP" "$TZ_LOC_KEY" &
  GUEST_SETTINGS=$!
fi

# The lock screen, as the phone has it: iOS starts at it, the side button (the Mac app's Lock)
# locks and turns the screen off, and Auto-Lock does after a while. iDroid leaves none
# (fwprep data: SpringBoard's SBDontLockEver as a managed preference); IDROID_LOCKSCREEN=0
# keeps it that way. Removed at every boot, for a Data volume made before.
if ! "$WATCH" && [ "${IDROID_LOCKSCREEN:-1}" != 0 ]; then
  rm -f "$ROOT_DIR/private/var/Managed Preferences/mobile/com.apple.springboard.plist"
fi

# iOS's volume, for the Mac app: ikernel's volume link (beside the root) on TCP 27045.
python3 -I /opt/idroid/docker/volume-relay.py "$DATA/volume.sock" 27045 &

# The packages, as the Mac app's Settings has them (IDROID_PACKAGES, vm/init): "sileo" (with
# ",tweaks": injected into SpringBoard and apps) is rootless's, Sileo and the Procursus bootstrap
# in /var/jb (fwprep jb); "roothide" is roothide's, in a jbroot (fwprep jb -roothide), with
# tweaks in the apps picked in Settings (ikernel reads /private/var/idroid/tweak-apps.txt). The
# first boot with one on downloads its archives (pinned SHA-256s), later ones only refresh what
# Carryseed manages there; the two never share a root, and fwprep refuses one while the other
# is installed. Off, what is installed stays as it is and nothing reaches it. "remove"
# (Settings > Packages > Remove, with both off) deletes either and the downloads (fwprep jb
# -remove); idroid-installd then takes the packages' apps off the Home Screen. What happened,
# and which kind is installed, goes to $DATA/packages.json for the Mac app (GET /api/packages).
# Safe mode (ikernel, after SpringBoard crashed twice with tweaks) ends with this boot, so its
# notice of the boot before goes too.
# Only on the models the table gives packages (its capabilities).
PACKAGE_ARGS=()
if "$MODEL_PACKAGES"; then
  rm -f "$ROOT_DIR/private/var/idroid/safe-mode.txt"
  packages_status() {  # sileo tweaks roothide error
    local installed s t r err_json inst_bool scheme_json
    installed="$(fwprep jb -status -root "$ROOT_DIR" 2>/dev/null | cut -d' ' -f1)"
    s=$([ "$1" = 1 ] && echo true || echo false)
    t=$([ "$2" = 1 ] && echo true || echo false)
    r=$([ "$3" = 1 ] && echo true || echo false)
    if [ -n "$4" ]; then
      python3 -c 'import json, sys; json.dump(dict(sileo=sys.argv[1] == "1", tweaks=sys.argv[2] == "1", roothide=sys.argv[3] == "1", error=sys.argv[4] or None, installed=bool(sys.argv[5]), scheme=sys.argv[5] or None), open(sys.argv[6] + ".new", "w"))' \
        "$1" "$2" "$3" "$4" "$installed" "$DATA/packages.json" &&
        mv "$DATA/packages.json.new" "$DATA/packages.json"
    else
      inst_bool=$([ -n "$installed" ] && echo true || echo false)
      scheme_json=$([ -n "$installed" ] && printf '"%s"' "$installed" || echo null)
      printf '{"sileo":%s,"tweaks":%s,"roothide":%s,"error":null,"installed":%s,"scheme":%s}\n' \
        "$s" "$t" "$r" "$inst_bool" "$scheme_json" > "$DATA/packages.json.new" &&
        mv "$DATA/packages.json.new" "$DATA/packages.json"
    fi
  }
  case ",${IDROID_PACKAGES:-}," in
  *,roothide,*)
    wait_dhcp
    setup_stage packages
    if JB_ERROR="$(fwprep jb -roothide -root "$ROOT_DIR" -cache "$DATA/cache/packages" 2>&1 >/dev/null)"; then
      JBROOT="$(fwprep jb -status -root "$ROOT_DIR" | sed -n 's/^roothide //p')"
      PACKAGE_ARGS=(--roothide "$JBROOT")
      packages_status 0 0 1 ""
    else
      echo "fwprep jb -roothide failed; booting without packages: $JB_ERROR" >&2
      packages_status 0 0 0 "$JB_ERROR"
    fi
    ;;
  *,sileo,*)
    wait_dhcp
    setup_stage packages
    if JB_ERROR="$(fwprep jb -root "$ROOT_DIR" -cache "$DATA/cache/packages" 2>&1 >/dev/null)"; then
      PACKAGE_ARGS=(--sileo)
      case ",$IDROID_PACKAGES," in *,tweaks,*) PACKAGE_ARGS+=(--tweaks) ;; esac
      packages_status 1 "$([ "${#PACKAGE_ARGS[@]}" = 2 ] && echo 1 || echo 0)" 0 ""
    else
      echo "fwprep jb failed; booting without packages: $JB_ERROR" >&2
      packages_status 0 0 0 "$JB_ERROR"
    fi
    ;;
  *,remove,*)
    setup_stage packages
    if JB_ERROR="$(fwprep jb -remove -root "$ROOT_DIR" -cache "$DATA/cache/packages" 2>&1 >/dev/null)"; then
      packages_status 0 0 0 ""
    else
      echo "fwprep jb -remove failed: $JB_ERROR" >&2
      packages_status 0 0 0 "$JB_ERROR"
    fi
    ;;
  *)
    if ! "$WARM_FAST" || [ ! -f "$DATA/packages.json" ]; then
      packages_status 0 0 0 ""
    fi
    ;;
  esac
fi

KERNEL_ARGS=(--root "$ROOT_DIR" --panel-port "$PANEL_PORT" --refresh "$REFRESH")
# iPadOS's cameracaptured builds a render pipeline ("#main") that crashes the Mac's Metal
# compiler service; backboardd's own pipeline in flight then fails and backboardd aborts, so
# opening Camera on an iPad restarted the Home Screen (iPad mini and iPad Air; not the
# iPhones). Until the GPU host handles that shader, cameracaptured gets no GPU on an iPad:
# Camera opens with a black preview.
if [ "$MODEL_FAMILY" = pad ]; then
  KERNEL_ARGS+=(--gpu-not cameracaptured)
fi
BOOT_ARGS=("${GPU_ARGS[@]}")
if [ "$WEB_PORT" != "0" ]; then
  KERNEL_ARGS+=(--battery-socket "$DATA/battery.sock")
fi

if [ -n "$GUEST_SETTINGS" ]; then
  wait "$GUEST_SETTINGS" || echo "time zone and Location Services not applied" >&2
fi
if "$FIRST_RUN"; then
  wait_dhcp
fi
setup_stage boot

if [ "$#" -gt 0 ]; then
  exec ikernel "${KERNEL_ARGS[@]}" "$@"
fi

# shellcheck disable=SC2086
exec ikernel "${KERNEL_ARGS[@]}" "${BOOT_ARGS[@]}" "${PACKAGE_ARGS[@]}" ${IDROID_ARGS:-} /sbin/launchd
