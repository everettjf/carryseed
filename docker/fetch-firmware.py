#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Downloads only the required IPSW members from Apple's CDN using HTTP Range requests.

Mirrors FirmwareDownload.java / Device.java so fwprep install can unpack the rootfs
inside a headless Linux Docker container without downloading unneeded IPSW payloads.
"""

import argparse
import base64
import hashlib
import os
import re
import struct
import sys
import time
import urllib.request
import zlib

import devices
from setup_status import publish

CONTENT_RANGE_RE = re.compile(r"^bytes (\d+)-(\d+)/(\d+|\*)$")

# The models and the members of each one's IPSW: the table fwprep installs from
# (tools/fwprep/devices.json, by devices.py).
DEVICES = {
    identifier: {
        "name": devices.title(d),
        "url": (d.get("ota") or d["ipsw"])["url"],
        "members": devices.members(d),
        "sha1": d.get("ota", {}).get("sha1"),
    }
    for identifier, d in devices.load().items()
}


def ota_plan(dev: dict) -> list[dict]:
    """An OTA update (the Apple TV's) is one file, downloaded whole and checked by its SHA-1."""
    ((name, size),) = dev["members"].items()
    return [{"name": name, "basename": name, "method": 0, "crc": None, "sha1": dev["sha1"],
             "csize": size, "usize": size, "data": 0}]


def file_sha1(path: str) -> str:
    h = hashlib.sha1()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(4 << 20)
            if not chunk:
                break
            h.update(chunk)
    return base64.b64encode(h.digest()).decode()


def parse_content_range(resp) -> tuple[int, int, int | None]:
    if resp.status != 206:
        raise RuntimeError(f"server ignored Range request (HTTP {resp.status}, expected 206)")
    cr = resp.headers.get("Content-Range", "").strip()
    m = CONTENT_RANGE_RE.match(cr)
    if not m:
        raise RuntimeError(f"missing or invalid Content-Range header: {cr!r}")
    r_start, r_end = int(m.group(1)), int(m.group(2))
    r_total = None if m.group(3) == "*" else int(m.group(3))
    if r_end < r_start:
        raise RuntimeError(f"malformed Content-Range: {cr!r}")
    return r_start, r_end, r_total


def object_size(url: str) -> int:
    probe = urllib.request.Request(
        url,
        headers={"Range": "bytes=0-0", "User-Agent": "iDroid-docker/1.0"},
    )
    with urllib.request.urlopen(probe, timeout=60) as resp:
        _, _, total = parse_content_range(resp)
        resp.read(1)
    if total is None or total <= 0:
        raise RuntimeError(f"server did not report object size for {url}")
    return total


def http_range(url: str, start: int, end: int | None = None, tail: int | None = None) -> bytes:
    """Reads bytes start..end (or the last `tail` bytes) of url.

    A connection that ends early (a proxy or a weak network cutting the body
    short) is resumed from where it stopped, as fetch_member does for the big
    members, instead of failing the whole setup."""
    if tail is None and end is None:
        raise ValueError("either end or tail must be specified for bounded metadata range read")
    if tail is None and end < start:
        raise ValueError(f"invalid range {start}-{end}")

    buf = bytearray()
    retries = 0
    while True:
        try:
            if tail is not None and end is None:
                # updates.cdn-apple.com is Fastly, which answers suffix ranges
                # (bytes=-N) with 501 Unsupported client range.
                total = object_size(url)
                start = max(0, total - tail)
                end = total - 1
            want = start + len(buf)
            if want > end:
                return bytes(buf)
            req = urllib.request.Request(
                url, headers={"Range": f"bytes={want}-{end}", "User-Agent": "iDroid-docker/1.0"}
            )
            with urllib.request.urlopen(req, timeout=60) as resp:
                r_start, r_end, r_total = parse_content_range(resp)
                if r_start != want or r_end != end:
                    raise RuntimeError(
                        f"unexpected Content-Range bytes {r_start}-{r_end}/{r_total} (wanted {want}-{end})"
                    )
                while len(buf) < end - start + 1:
                    chunk = resp.read(min(65536, end - start + 1 - len(buf)))
                    if not chunk:
                        break
                    buf += chunk
            if len(buf) == end - start + 1:
                return bytes(buf)
            raise RuntimeError(f"short range body: got {len(buf)} of {end - start + 1} bytes")
        except Exception as e:
            retries += 1
            if retries > 10:
                raise RuntimeError(f"failed reading {url} bytes {start}-{end}: {e}") from e
            wait = min(30, 2 * retries)
            print(f"[fetch] metadata read interrupted ({e}), retrying in {wait}s...", flush=True)
            time.sleep(wait)


def parse_zip_plan(url: str, expected_members: dict[str, int]) -> list[dict]:
    tail = http_range(url, 0, tail=65536)
    eocd = tail.rfind(b"PK\x05\x06")
    if eocd < 0 or eocd + 22 > len(tail):
        raise RuntimeError("not a zip archive (EOCD not found)")

    cd_size, cd_offset = struct.unpack_from("<II", tail, eocd + 12)
    if cd_offset == 0xFFFFFFFF or cd_size == 0xFFFFFFFF:
        loc = eocd - 20
        if loc < 0 or tail[loc : loc + 4] != b"PK\x06\x07":
            raise RuntimeError("ZIP64 locator not found")
        z64_off = struct.unpack_from("<Q", tail, loc + 8)[0]
        rec = http_range(url, z64_off, z64_off + 55)
        if rec[:4] != b"PK\x06\x06":
            raise RuntimeError("bad ZIP64 end record")
        cd_size, cd_offset = struct.unpack_from("<QQ", rec, 40)

    if cd_size > 16 << 20:
        raise RuntimeError(f"central directory too large: {cd_size}")
    cd = http_range(url, cd_offset, cd_offset + cd_size - 1)

    plan = []
    pos = 0
    while pos + 46 <= len(cd) and cd[pos : pos + 4] == b"PK\x01\x02":
        method = struct.unpack_from("<H", cd, pos + 10)[0]
        crc, csize, usize = struct.unpack_from("<III", cd, pos + 16)
        nlen, elen, clen = struct.unpack_from("<HHH", cd, pos + 28)
        hdr_off = struct.unpack_from("<I", cd, pos + 42)[0]
        name = cd[pos + 46 : pos + 46 + nlen].decode("utf-8", errors="replace")

        ep = pos + 46 + nlen
        eend = ep + elen
        while ep + 4 <= eend:
            eid, esz = struct.unpack_from("<HH", cd, ep)
            if eid == 1:
                fp = ep + 4
                if usize == 0xFFFFFFFF:
                    usize = struct.unpack_from("<Q", cd, fp)[0]
                    fp += 8
                if csize == 0xFFFFFFFF:
                    csize = struct.unpack_from("<Q", cd, fp)[0]
                    fp += 8
                if hdr_off == 0xFFFFFFFF:
                    hdr_off = struct.unpack_from("<Q", cd, fp)[0]
            ep += 4 + esz

        if name in expected_members:
            if csize != expected_members[name] or method not in (0, 8):
                raise RuntimeError(f"unexpected member metadata for {name}: csize={csize} method={method}")
            plan.append(
                {
                    "name": name,
                    "basename": os.path.basename(name),
                    "method": method,
                    "crc": crc,
                    "csize": csize,
                    "usize": usize,
                    "header": hdr_off,
                }
            )
        pos += 46 + nlen + elen + clen

    if len(plan) != len(expected_members):
        found = {m["name"] for m in plan}
        missing = set(expected_members) - found
        raise RuntimeError(f"archive missing expected members: {missing}")

    plan.sort(key=lambda m: m["csize"])
    for m in plan:
        lh = http_range(url, m["header"], m["header"] + 29)
        if lh[:4] != b"PK\x03\x04":
            raise RuntimeError(f"bad local header for {m['name']}")
        lnlen, lelen = struct.unpack_from("<HH", lh, 26)
        m["data"] = m["header"] + 30 + lnlen + lelen
    return plan


def file_crc32(path: str) -> int:
    crc = 0
    with open(path, "rb") as f:
        while True:
            chunk = f.read(4 << 20)
            if not chunk:
                break
            crc = zlib.crc32(chunk, crc)
    return crc & 0xFFFFFFFF


def fetch_member(url: str, out_dir: str, m: dict, report) -> None:
    whole = os.path.join(out_dir, m["basename"])
    part = whole + ".part"
    if os.path.exists(whole):
        if os.path.getsize(whole) == m["usize"]:
            print(f"[fetch] already present: {m['basename']} ({m['usize']:,} bytes)", flush=True)
            report(m["csize"])
            return
        os.remove(whole)

    have = os.path.getsize(part) if os.path.exists(part) else 0
    if have > m["csize"]:
        os.remove(part)
        have = 0

    total = m["csize"]
    report(have)
    retries = 0
    while have < total:
        want_start = m["data"] + have
        want_end = m["data"] + total - 1
        req = urllib.request.Request(
            url,
            headers={
                "Range": f"bytes={want_start}-{want_end}",
                "User-Agent": "iDroid-docker/1.0",
            },
        )
        t0 = time.monotonic()
        last_log = t0
        last_bytes = have
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                r_start, r_end, _ = parse_content_range(resp)
                if r_start != want_start or r_end != want_end:
                    raise RuntimeError(
                        f"{m['basename']}: unexpected Content-Range {r_start}-{r_end} "
                        f"(wanted {want_start}-{want_end})"
                    )
                with open(part, "ab") as f:
                    while have < total:
                        buf = resp.read(min(1 << 20, total - have))
                        if not buf:
                            break
                        f.write(buf)
                        have += len(buf)
                        report(have)
                        now = time.monotonic()
                        if now - last_log >= 5.0:
                            rate = (have - last_bytes) / (now - last_log) / (1024 * 1024)
                            pct = have * 100.0 / total
                            print(
                                f"[fetch] {m['basename']}: {pct:5.1f}% "
                                f"({have / (1024**2):.1f}/{total / (1024**2):.1f} MiB, {rate:.1f} MiB/s)",
                                flush=True,
                            )
                            last_log = now
                            last_bytes = have
            retries = 0
        except Exception as e:
            retries += 1
            if retries > 10:
                raise RuntimeError(f"failed downloading {m['basename']}: {e}") from e
            wait = min(30, 2 * retries)
            print(f"[fetch] {m['basename']}: interrupted ({e}), retrying in {wait}s...", flush=True)
            time.sleep(wait)

    if m.get("sha1"):
        print(f"[fetch] verifying SHA-1 of {m['basename']}...", flush=True)
        got = file_sha1(part)
        if got != m["sha1"]:
            os.remove(part)
            raise RuntimeError(f"{m['basename']}: SHA-1 mismatch (got {got}, want {m['sha1']})")
        os.replace(part, whole)
        print(f"[fetch] ready: {m['basename']}", flush=True)
        return

    print(f"[fetch] verifying CRC32 of {m['basename']}...", flush=True)
    if m["method"] == 8:
        with open(part, "rb") as f:
            raw = f.read()
        data = zlib.decompress(raw, -zlib.MAX_WBITS)
        if len(data) != m["usize"] or (zlib.crc32(data) & 0xFFFFFFFF) != m["crc"]:
            os.remove(part)
            raise RuntimeError(f"{m['basename']}: CRC/size mismatch after inflate")
        with open(part, "wb") as f:
            f.write(data)
    else:
        got_crc = file_crc32(part)
        if got_crc != m["crc"]:
            os.remove(part)
            raise RuntimeError(f"{m['basename']}: CRC mismatch (got {got_crc:#x}, want {m['crc']:#x})")

    os.replace(part, whole)
    print(f"[fetch] ready: {m['basename']}", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Fetch iDroid IPSW firmware members via HTTP Range.")
    ap.add_argument("--device", default=devices.DEFAULT, choices=sorted(DEVICES))
    ap.add_argument("--out", required=True, help="Destination directory for firmware files")
    ap.add_argument("--member", help="Fetch just this member for an existing root")
    args = ap.parse_args()

    dev = DEVICES[args.device]
    os.makedirs(args.out, exist_ok=True)
    print(f"[fetch] planning firmware download for {dev['name']}...", flush=True)
    members = dev["members"]
    if args.member:
        if args.member not in members:
            ap.error(f"unknown member for {args.device}: {args.member}")
        members = {args.member: members[args.member]}
    plan = ota_plan(dev) if dev["sha1"] else parse_zip_plan(dev["url"], members)
    total = sum(m["csize"] for m in plan)
    completed = 0
    next_update = 0.0

    def report(have):
        nonlocal next_update
        now = time.monotonic()
        done = completed + have
        if now >= next_update or done == total:
            publish("download", args.device, True, done=done, total=total, detail=m["name"])
            next_update = now + 0.5

    for m in plan:
        fetch_member(dev["url"], args.out, m, report)
        completed += m["csize"]
    print("[fetch] all firmware members ready.", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
