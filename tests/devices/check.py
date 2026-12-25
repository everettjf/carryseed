#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Runs one list of checks on every device that runs in Carryseed, and prints what each can do.

A device is expected to do everything on the list; what a system has no way to do is in NONE
below, with the reason. See README.md."""
import json
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

BUILD = Path(__file__).resolve().parents[2] / "build/devices"
BUNDLE = "com.carryseed.check"
# family: the build it takes, one of the system's apps, and a build it must refuse.
KINDS = {
    "phone": ("ios", "com.apple.Preferences", "tvos"), "pad": ("ios", "com.apple.Preferences", "watchos"),
    "vision": ("visionos", "com.apple.Preferences", "tvos"), "tv": ("tvos", "com.apple.TVSettings", "ios"),
    "home": ("tvos", "com.apple.mobilesafari", "ios"), "watch": ("watchos", "com.apple.NanoSettings", "ios"),
}
NONE = {
    "type": {"watch": "the check has no text field there"},
    "paste": {"watch": "watchOS has no pasteboard", "tv": "tvOS has no pasteboard", "home": "tvOS has no pasteboard"},
    "turn": {"watch": "does not turn", "tv": "does not turn", "home": "does not turn", "vision": "does not turn"},
    "iphone app": {f: "runs its own system's apps" for f in ("phone", "pad", "tv", "home", "watch")},
}


class Failed(Exception):
    pass


def carryseed(device, op, *args, timeout=400, ok=True):
    run = subprocess.run(["carryseed", op, *([f"device={device}"] if device else []), *args],
                         capture_output=True, text=True, timeout=timeout)
    try:
        answer = json.loads(run.stdout)
    except ValueError:
        raise Failed(f"{op}: {(run.stdout + run.stderr).strip()[:200]}")
    if ok and not answer.get("ok"):
        raise Failed(f"{op}: {answer.get('error')}")
    return answer


def texts(device):
    return [t["text"] for t in carryseed(device, "screen", "image=false").get("texts", [])]


def see(device, word, seconds=20):
    end = time.time() + seconds
    while True:
        seen = texts(device)
        if any(word in t for t in seen):
            return
        if time.time() > end:
            raise Failed(f"no {word!r} on the screen: {seen[:6]}")
        time.sleep(1)


def png(width, height):
    """A picture of one colour."""
    def part(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = (b"\0" + b"\x30\x90\x60" * width) * height
    return (b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + part(b"IDAT", zlib.compress(rows)) + part(b"IEND", b""))


class Check:
    def __init__(self, device):
        self.id, self.family = device["id"], device["family"]
        self.kind, self.own, self.other = KINDS[self.family]

    def do(self, op, *args, **more):
        return carryseed(self.id, op, *args, **more)

    def press(self, word):
        if self.family == "tv":
            self.do("key", "name=return")
        else:
            self.do("tap", f"text={word}")

    def check_system_app(self):
        self.do("open", f"bundle={self.own}")
        for _ in range(10):  # (right after a start an app takes some seconds to draw)
            time.sleep(1.5)
            if len(texts(self.id)) >= 2:
                return
        raise Failed("nothing to read in it")

    def check_refuses(self):
        answer = self.do("install", f"file={BUILD / self.other}.ipa", ok=False)
        if answer.get("ok") or "is made for" not in answer.get("error", ""):
            raise Failed(f"an app of another system: {answer}")

    def check_install(self):
        self.do("install", f"file={BUILD / self.kind}.ipa")
        self.do("open", f"bundle={BUNDLE}")
        time.sleep(3)
        if "Update Location" in texts(self.id):  # a HomeView's own question, once
            self.do("tap", "text=Don't Update")
        see(self.id, "Checking")

    def logged(self, words):
        """What the app got, by its log: the text recognition can misread small or mixed text."""
        for _ in range(8):
            lines = self.do("log", f"bundle={BUNDLE}")["lines"]
            if any(("CarryseedCheck " + words).lower() in line.lower() for line in lines):
                return
            time.sleep(1)
        raise Failed(f"the app did not see it: {[line[-60:] for line in lines[-3:]]}")

    def check_touch(self):
        if self.family == "tv":
            self.do("key", "name=up")  # (from the text field, where the focus begins)
        self.press("Press me")
        self.logged("pressed")

    def field(self):
        if self.family == "tv":
            self.do("key", "name=down")
            self.do("key", "name=return")
            time.sleep(3)
        else:
            self.do("tap", "text=Write here")

    def check_type(self):
        self.field()
        self.do("type", "text=quick fox")
        self.logged("text quick fox")

    def check_paste(self):
        self.do("type", "text= 你好", "paste=true")
        self.logged("text quick fox 你好")

    def shape(self):
        size = self.do("screen", "image=false", "text=false")
        return size["width"] > size["height"]

    def presses(self):
        return sum("CarryseedCheck pressed" in line for line in self.do("log", f"bundle={BUNDLE}")["lines"])

    def check_turn(self):
        try:
            before = self.shape()
            for way in ("left", "right"):
                self.do("rotate", f"to={way}")
                see(self.id, "Checking", 10)  # (upside down or sideways it does not read)
                if self.shape() == before:
                    raise Failed(f"{way}: the picture did not turn")
                count = self.presses()
                self.do("tap", "text=Pressed")
                time.sleep(1)
                if self.presses() != count + 1:
                    raise Failed(f"{way}: a tap missed the button")
        finally:
            self.do("rotate", "to=portrait")

    def check_files(self):
        self.do("push", f"file={BUILD / self.kind}.tool", "path=/private/var/mobile/check-tool", "mode=755")
        with tempfile.TemporaryDirectory() as folder:
            self.do("pull", "path=/private/var/mobile/check-tool", f"file={folder}/back")
            if Path(folder, "back").read_bytes() != (BUILD / f"{self.kind}.tool").read_bytes():
                raise Failed("it came back different")

    def check_program(self):
        run = subprocess.run(["carryseed", "exec", f"device={self.id}", "--", "/private/var/mobile/check-tool", "works"],
                             capture_output=True, text=True, timeout=100)
        if "check-tool Darwin" not in run.stdout or "works" not in run.stdout:
            raise Failed((run.stdout + run.stderr).strip()[:200])

    def check_watch(self):
        """A program that watches a folder hears of the file made in it, and of no other."""
        run = subprocess.run(["carryseed", "exec", f"device={self.id}", "--", "/private/var/mobile/check-tool", "watch"],
                             capture_output=True, text=True, timeout=100)
        if "heard inside" not in run.stdout or "heard outside" in run.stdout:
            raise Failed((run.stdout + run.stderr).strip()[-300:])

    def check_wifi(self):
        """The system is on the Mac's network by Wi-Fi, offline with Wi-Fi off, and back after it, and
        after Control Center's button too (a watch has none, and stays on its network)."""
        run = subprocess.run(["carryseed", "exec", f"device={self.id}", "user=root", "timeout=150", "--",
                              "/private/var/mobile/check-tool", "wifi"], capture_output=True, text=True, timeout=160)
        lines = ["first: network Carryseed, online", "off: network none, offline", "again: network Carryseed, online",
                 "joined: network Carryseed, online"] + ["left: network none, offline"] * (self.family != "watch")
        for line in lines:
            if line not in run.stdout:
                raise Failed((run.stdout + run.stderr).strip()[-300:])

    def check_user_files(self):
        """Files in and out: an app's Documents on every system, Files and Photos where they are."""
        places = [p["place"] for p in self.do("files", "action=list")["places"]]
        wanted = [f"app:{BUNDLE}"] + (["files", "photos"] if self.family in ("phone", "pad", "vision") else [])
        if missing := [p for p in wanted if p not in places]:
            raise Failed(f"no {missing} in {places}")
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder, "Über + 1%.txt")
            file.write_text("out and back")
            for place in wanted[:2]:
                self.do("files", "action=put", f"file={file}", f"place={place}", "path=check folder")
                self.do("files", "action=get", f"place={place}", "path=check folder", f"file={folder}/{place[:3]}")
                if Path(folder, place[:3], file.name).read_text() != "out and back":
                    raise Failed(f"{place}: it came back different")
                self.do("files", "action=delete", f"place={place}", "path=check folder")
                if "check folder" in [e["name"] for e in self.do("files", "action=list", f"place={place}")["entries"]]:
                    raise Failed(f"{place}: it is not deleted")
            if "photos" in wanted:
                picture = Path(folder, "check.png")
                picture.write_bytes(png(64, 64))
                self.do("files", "action=put", f"file={picture}", "place=photos")

    def check_debug(self):
        """An app started for lldb stands, says so in lldb's protocol, and goes on without it."""
        host, port = self.do("debug", f"bundle={BUNDLE}", "start=true")["address"].split(":")
        with socket.create_connection((host, int(port)), 10) as link:
            link.settimeout(20)
            for ask, want in ((b"$?#3f", b"$T"), (b"$D#44", b"$OK")):
                link.sendall(ask)
                got = b""
                while b"#" not in got:
                    more = link.recv(65536)
                    if not more:
                        raise Failed("the debugger's server ended")
                    got += more
                if want not in got:
                    raise Failed(f"{ask} was answered {got[:80]}")
        see(self.id, "Checking")

    def check_home_log(self):
        if not self.do("log", "lines=1").get("started"):
            raise Failed("nothing kept")

    def check_iphone_app(self):
        self.do("uninstall", f"bundle={BUNDLE}")
        self.do("install", f"file={BUILD}/ios.ipa")
        self.do("open", f"bundle={BUNDLE}")
        try:
            see(self.id, "Checking", 10)
        except Failed:  # (KNOWN-ISSUES: opened right after its install, now and then without a window)
            self.do("open", f"bundle={BUNDLE}")
            see(self.id, "Checking")
            print("       (its window came only when opened again)")

    def check_uninstall(self):
        self.do("uninstall", f"bundle={BUNDLE}")
        if any(a["bundle"] == BUNDLE for a in self.do("apps")["apps"]):
            raise Failed("still listed")

    def check_restart(self):
        self.do("stop")
        self.do("start", "timeout=600", timeout=700)
        self.check_system_app()

    def check_home(self):
        self.do("key", "name=home")
        time.sleep(2)
        if self.family == "watch" and "Checking" in texts(self.id):
            self.do("key", "name=home")  # (a watch nobody has touched for a minute only wakes at the first)
            time.sleep(2)
        if "Checking" in texts(self.id):
            raise Failed("the app is still in front")


ORDER = ["system app", "refuses", "install", "touch", "type", "paste", "turn", "files",
         "program", "watch", "wifi", "user files", "debug", "home log", "home", "iphone app", "uninstall", "restart"]


def main():
    wanted = sys.argv[1:]
    devices = [d for d in carryseed(None, "devices")["devices"] if d.get("running")
               and (not wanted or d["name"] in wanted or d["id"] in wanted)]
    if not devices or not (BUILD / "ios.ipa").exists():
        sys.exit("Start the devices to check in Carryseed, and run tests/devices/build.sh first.")
    failed = 0
    for device in devices:
        check = Check(device)
        print(f"== {device['name']} ({device['model']}, {device['system']})", flush=True)
        before = {c.get("file") for c in check.do("crash", "action=list").get("reports", [])}
        for name in ORDER:
            why = NONE.get(name, {}).get(check.family)
            if why:
                print(f"  -    {name}: {why}")
                continue
            try:
                getattr(check, "check_" + name.replace(" ", "_"))()
                print(f"  ok   {name}", flush=True)
            except (Failed, subprocess.TimeoutExpired, KeyError) as e:
                failed += 1
                print(f"  FAIL {name}: {e}", flush=True)
        for report in check.do("crash", "action=list").get("reports", []):
            if report.get("file") not in before:
                failed += 1
                print(f"  FAIL crashed meanwhile: {report.get('process')} ({report.get('file')})")
    print("all passed" if not failed else f"{failed} failed")
    sys.exit(bool(failed))


if __name__ == "__main__":
    main()
