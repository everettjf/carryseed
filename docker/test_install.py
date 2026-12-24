# SPDX-License-Identifier: GPL-3.0-or-later
import importlib.util
import base64
import io
import json
import os
import plistlib
import stat
import struct
import sys
import tempfile
import threading
import time
import unittest
import zipfile
import zlib
from pathlib import Path
from unittest.mock import Mock, patch

from setup_status import publish

spec = importlib.util.spec_from_file_location("web_panel", Path(__file__).with_name("web-panel.py"))
panel = importlib.util.module_from_spec(spec)
spec.loader.exec_module(panel)


def ipa(files):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        for name, value in files.items():
            info = zipfile.ZipInfo(name)
            info.external_attr = (stat.S_IFLNK | 0o777 if isinstance(value, str) else 0o755) << 16
            archive.writestr(info, value)
    data.seek(0)
    return data


class HoldTests(unittest.TestCase):
    def setUp(self):
        self.asked = []
        self.hold = panel.Hold(path="/", control=self.asked.append)

    def test_holds_and_lets_go_once(self):
        self.assertFalse(self.hold.release())
        self.hold.take()
        with self.assertRaises(ValueError):
            self.hold.take()
        self.assertTrue(self.hold.release())
        self.assertFalse(self.hold.release())
        self.assertEqual(self.asked, [panel.Hold.FIFREEZE, panel.Hold.FITHAW])

    def test_lets_go_by_itself(self):
        self.hold.LIMIT = 0.05
        self.hold.take()
        time.sleep(0.3)
        self.assertEqual(self.asked, [panel.Hold.FIFREEZE, panel.Hold.FITHAW])
        self.assertFalse(self.hold.release())  # the clone was not whole
        self.hold.take()
        self.assertTrue(self.hold.release())

    def test_a_refused_freeze_leaves_nothing_held(self):
        def refuse(request):
            raise OSError("busy")
        hold = panel.Hold(path="/", control=refuse)
        with self.assertRaises(OSError):
            hold.take()
        self.assertFalse(hold.release())


class DevelopTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.data = Path(self.dir.name)
        self.root = self.data / "root"
        (self.root / "private/var/idroid").mkdir(parents=True)
        (self.root / "private/var/jb/usr/lib/TweakInject").mkdir(parents=True)
        (self.root / "var").symlink_to("private/var")
        (self.data / "packages.json").write_text(json.dumps({"installed": True, "scheme": "rootless", "sileo": True, "tweaks": True}))

    def test_guest_path_follows_ios_links_inside_the_root(self):
        self.assertEqual(panel.guest_path("/var/jb/usr/lib/x", self.root),
                         self.root / "private/var/jb/usr/lib/x")
        (self.root / "abs").symlink_to("/private/var/jb")
        self.assertEqual(panel.guest_path("/abs/usr/x", self.root), self.root / "private/var/jb/usr/x")

    def test_guest_path_refuses_what_is_not_ios(self):
        (self.root / "out").symlink_to("../..")
        for bad in ("relative", "/a/../b", "", "/", None, "/x\0y"):
            with self.assertRaises(ValueError):
                panel.guest_path(bad, self.root)
        # A link that climbs stays at the root.
        self.assertEqual(panel.guest_path("/out/etc/x", self.root, create_parents=True).parent, self.root / "etc")

    def test_push_and_pull(self):
        with patch.object(panel.os, "chown"):
            self.assertEqual(panel.push_file("/var/mobile/a/b.txt", b"hello", 0o600, "mobile", self.root), 5)
        self.assertEqual(panel.pull_file("/var/mobile/a/b.txt", self.root), b"hello")
        self.assertEqual((self.root / "private/var/mobile/a/b.txt").stat().st_mode & 0o777, 0o600)
        with self.assertRaises(ValueError):
            panel.pull_file("/var/mobile/none", self.root)
        with self.assertRaises(ValueError):
            panel.push_file("/var/mobile/x", b"", 0o644, "nobody", self.root)

    def test_filter_bundles_reads_both_forms(self):
        import plistlib
        self.assertEqual(panel._filter_bundles(plistlib.dumps({"Filter": {"Bundles": ["com.apple.springboard"]}})),
                         ["com.apple.springboard"])
        self.assertEqual(panel._filter_bundles(b'{ Filter = { Bundles = ( "com.apple.springboard", com.apple.Preferences ); }; }'),
                         ["com.apple.springboard", "com.apple.Preferences"])
        with self.assertRaises(ValueError):
            panel._filter_bundles(b"not a plist")

    def test_run_command_leaves_a_request_only_root_can_write(self):
        seen = {}

        def answer(command, name, fifo, data, wait):
            request = self.root / "private/var/idroid/run-request"
            seen["command"], seen["mode"] = command, request.stat().st_mode & 0o777
            seen["request"] = json.loads(request.read_text())
            (self.root / "private/var/idroid/run-output").write_bytes(b"out\n")
            return "exit 3"

        with patch.object(panel, "_ask_installd", answer), patch.object(panel.os, "chown"):
            result = panel.run_command(["/bin/x", "a b"], "mobile", 5, None, None, self.data)
        self.assertEqual(result, {"result": "exit 3", "code": 3, "output": "out\n"})
        self.assertEqual((seen["command"], seen["mode"]), (b"-run\n", 0o600))
        self.assertEqual(seen["request"], {"argv": ["/bin/x", "a b"], "user": "mobile", "timeout": 5})
        for bad in ([], ["relative"], "text", [1]):
            with self.assertRaises(ValueError):
                panel.run_command(bad, "root", 5, None, None, self.data)
        with self.assertRaises(ValueError):
            panel.run_command(["/bin/x"], "daemon", 5, None, None, self.data)

    def test_install_list_and_remove_a_tweak(self):
        dylib = b"\xca\xfe\xba\xbe" + b"\0" * 64
        plist = b'{ Filter = { Bundles = ( "com.apple.springboard", "com.example.app" ); }; }'
        with patch.object(panel, "restart_springboard", return_value=True), \
                patch.object(panel, "watch_springboard", return_value="loaded"), \
                patch.object(panel, "tweaks_loaded", return_value={"Demo": ["SpringBoard"]}), \
                patch.object(panel, "kill_app", return_value="ended 1"), patch.object(panel.os, "chown"):
            done = panel.install_tweak("Demo", dylib, plist, None, self.data, self.root)
            self.assertEqual(done["reloaded"], {"com.apple.springboard": "restarted", "com.example.app": "ended 1"})
            self.assertEqual((done["installed"], done["springboard"]), ("Demo", "loaded"))
            self.assertEqual(panel.list_tweaks(self.data, self.root),
                             [{"name": "Demo", "bundles": ["com.apple.springboard", "com.example.app"], "size": 68,
                               "loadedIn": ["SpringBoard"]}])
            self.assertEqual(panel.remove_tweak("Demo", None, self.data, self.root)["removed"], "Demo")
        self.assertEqual(panel.list_tweaks(self.data, self.root), [])
        for name, body, filt in (("../x", dylib, plist), ("Demo", b"text", plist), ("Demo", dylib, b"{ Filter = { Bundles = ( ); }; }")):
            with self.assertRaises(ValueError):
                panel.install_tweak(name, body, filt, None, self.data, self.root)

    def look(self, request, run=None, loaded=True, **more):
        """panel.look with stand-ins for iOS. Returns its answer and the programs it ran."""
        helpers = self.data / "look-helpers"
        helpers.mkdir(exist_ok=True)
        for name, body in (("carryseed-look", b"PROGRAM"), ("CarryseedLook.dylib", b"\xca\xfe\xba\xbe"),
                           ("CarryseedLook.plist", b'{ Filter = { Bundles = ( "com.apple.springboard" ); }; }')):
            (helpers / name).write_bytes(body)
        ran = []

        def program(argv, *rest):
            ran.append(argv)
            return run or {"result": "exit 0", "code": 0, "output": "a view\n"}

        with patch.object(panel, "LOOK_HELPERS", helpers), patch.object(panel, "run_command", program), \
                patch.object(panel, "restart_springboard", return_value=True), patch.object(panel.os, "chown"), \
                patch.object(panel, "watch_springboard", return_value=more.get("springboard", "loaded")), \
                patch.object(panel, "front_app", return_value=more.get("front", "")), \
                patch.object(panel, "bundle_processes", return_value=more.get("pids", [7])), \
                patch.object(panel, "_has_look", return_value=loaded):
            return panel.look(request, None, self.data, self.root), ran

    def test_look_at_views_and_classes(self):
        # The first time the tweak goes in; then it is there.
        answer, ran = self.look({"what": "views", "x": 0.5, "y": 0.25, "limit": 20})
        self.assertIn("CarryseedLook", answer["note"])
        self.assertEqual((answer["bundle"], answer["output"]), ("com.apple.springboard", "a view"))
        asked = json.loads((self.root / "private/var/idroid/look/request").read_text())
        self.assertEqual((asked["bundle"], asked["x"], asked["y"], asked["limit"]), ("com.apple.springboard", 0.5, 0.25, 20))
        self.assertEqual(ran[-1][1:], ["ask", asked["token"]])
        answer, _ = self.look({"what": "views"}, front="com.example.app")
        self.assertEqual((answer.get("note"), answer["bundle"]), (None, "com.example.app"))
        # Classes of the system are looked up without an app.
        _, ran = self.look({"what": "class", "class": "UIView", "match": "frame"})
        self.assertEqual(ran[-1][1:], ["class", "UIView", "frame", ""])

    def test_look_says_why_not(self):
        self.look({"what": "views"})
        for request, more, words in (
                ({"what": "views"}, {"loaded": False, "front": "com.example.app"}, "kill bundle=com.example.app"),
                ({"what": "views", "bundle": "com.example.app"}, {"pids": []}, "is not running"),
                ({"what": "views"}, {"run": {"result": "exit 3", "code": 3, "output": ""}}, "did not answer"),
                ({"what": "views"}, {"run": {"result": None, "code": None, "output": ""}}, "does not answer"),
                ({"what": "classes", "match": "x"}, {"run": {"result": "exit 2", "code": 2, "output": "No such class\n"}}, "No such class"),
                ({"what": "views", "x": 0.5}, {}, "go together"), ({"what": "views", "x": 2, "y": 0}, {}, "x must be"),
                ({"what": "classes", "framework": "../x"}, {}, "framework"), ({"what": "class"}, {}, "class")):
            with self.subTest(request=request), self.assertRaisesRegex(ValueError, words):
                self.look(request, **more)

    def test_look_without_a_loader_takes_its_tweak_out(self):
        with self.assertRaisesRegex(ValueError, "tweak setup"):
            self.look({"what": "views"}, springboard="not loaded")
        self.assertFalse((self.root / "private/var/jb/usr/lib/TweakInject/CarryseedLook.dylib").exists())

    def test_a_package_installed_again_restarts_what_its_tweaks_go_into(self):
        # The filter file is the same as before (same date, same size): the dylib may still be new.
        folder = self.root / "private/var/jb/usr/lib/TweakInject"
        (folder / "Demo.dylib").write_bytes(b"\xca\xfe\xba\xbe")
        (folder / "Demo.plist").write_bytes(b'{ Filter = { Bundles = ( "com.apple.springboard" ); }; }')
        (folder / "Other.plist").write_bytes(b'{ Filter = { Bundles = ( "com.example.other" ); }; }')

        def run(argv, *rest):
            if argv[0].endswith("dpkg-deb"):
                return {"result": "exit 0", "code": 0, "output": "dev.example.demo\n"}
            if argv[1] == "-L":
                return {"result": "exit 0", "code": 0, "output": "/var/jb/Library/MobileSubstrate/DynamicLibraries\n"
                        "/var/jb/Library/MobileSubstrate/DynamicLibraries/Demo.dylib\n"
                        "/var/jb/Library/MobileSubstrate/DynamicLibraries/Demo.plist\n"}
            return {"result": "exit 0", "code": 0, "output": ""}

        with patch.object(panel, "run_command", run), patch.object(panel, "restart_springboard", return_value=True), \
                patch.object(panel, "watch_springboard", return_value="loaded"), patch.object(panel.os, "chown"):
            done = panel.install_deb(b"!<arch>\n" + b"\0" * 16, None, self.data, self.root)
        self.assertEqual(done["reloaded"], {"com.apple.springboard": "restarted"})
        self.assertEqual((done["package"], done["springboard"]), ("dev.example.demo", "loaded"))

    def test_removing_a_tweak_a_package_installed_removes_the_package(self):
        folder = self.root / "private/var/jb/usr/lib/TweakInject"
        (folder / "Demo.dylib").write_bytes(b"\xca\xfe\xba\xbe")
        (folder / "Demo.plist").write_bytes(b'{ Filter = { Bundles = ( "com.apple.springboard" ); }; }')
        ran = []

        def run(argv, *rest):
            ran.append(argv[1:])
            if argv[1] == "-S":
                return {"result": "exit 0", "code": 0, "output": "dev.example.other: /var/jb/usr/share/doc/Demo.dylib\n"
                        "dev.example.demo: /var/jb/Library/MobileSubstrate/DynamicLibraries/Demo.dylib\n"}
            return {"result": "exit 0", "code": 0, "output": ""}

        with patch.object(panel, "run_command", run), patch.object(panel, "restart_springboard", return_value=True), \
                patch.object(panel, "watch_springboard", return_value="loaded"):
            done = panel.remove_tweak("Demo", None, self.data, self.root)
        self.assertEqual((done["removed"], done["package"], done["springboard"]), ("Demo", "dev.example.demo", "restarted"))
        self.assertEqual(ran, [["-S", "*/Demo.dylib"], ["-r", "dev.example.demo"]])
        self.assertTrue((folder / "Demo.dylib").exists())  # dpkg's to delete, not ours

        def refuses(argv, *rest):
            return {"result": "exit 1", "code": 1, "output": "" if argv[1] == "-S" else "dpkg: error\n"}

        # No package owns it: its files are deleted, as before.
        with patch.object(panel, "run_command", refuses), patch.object(panel, "restart_springboard", return_value=True), \
                patch.object(panel, "watch_springboard", return_value="loaded"):
            self.assertNotIn("package", panel.remove_tweak("Demo", None, self.data, self.root))
        self.assertFalse((folder / "Demo.dylib").exists())

    def test_a_tweak_that_crashes_springboard_is_taken_out_again(self):
        dylib = b"\xca\xfe\xba\xbe" + b"\0" * 64
        plist = b'{ Filter = { Bundles = ( "com.apple.springboard" ); }; }'
        logs = self.root / "private/var/idroid/logs"
        logs.mkdir()
        (logs / "com.apple.springboard.previous.log").write_text("starting\n*** Terminating app: Demo\n")
        marker = self.root / "private/var/idroid/safe-mode-reset"
        asked = []

        def restart(fifo=None):
            # The first request is for the tweak. Of those that end safe mode, the first is lost
            # (SpringBoard in safe mode is still starting); at the next ikernel takes the file.
            asked.append(marker.exists())
            if asked.count(True) == 2:
                marker.unlink()
            return True

        with patch.object(panel, "restart_springboard", restart), \
                patch.object(panel, "guest_processes", return_value=[7]), \
                patch.object(panel, "springboard_answers", return_value=True), patch.object(panel.time, "sleep"), \
                patch.object(panel.time, "monotonic", side_effect=iter(range(0, 10000, 3)).__next__), \
                patch.object(panel, "watch_springboard", side_effect=["crashed", "loaded"]), patch.object(panel.os, "chown"):
            done = panel.install_tweak("Demo", dylib, plist, None, self.data, self.root)
        self.assertEqual((done["installed"], done["removed"], done["springboard"], done["recovered"]),
                         (None, "Demo", "crashed", True))
        self.assertEqual(done["log"][-1], "*** Terminating app: Demo")
        self.assertEqual(list((self.root / "private/var/jb/usr/lib/TweakInject").iterdir()), [])
        # Asked again until ikernel, which ends its safe mode on finding the file, has taken it.
        self.assertEqual(asked, [False, True, True])

    def test_a_tweak_after_which_no_springboard_comes_up_is_taken_out(self):
        # launchd restarts iOS at SpringBoard's third crash in a row: nothing is left to ask.
        dylib = b"\xca\xfe\xba\xbe" + b"\0" * 64
        plist = b'{ Filter = { Bundles = ( "com.apple.springboard" ); }; }'
        with patch.object(panel, "restart_springboard", return_value=True) as restart, \
                patch.object(panel, "guest_processes", return_value=[7]), \
                patch.object(panel, "watch_springboard", return_value="not restarted"), patch.object(panel.os, "chown"):
            done = panel.install_tweak("Demo", dylib, plist, None, self.data, self.root)
        self.assertEqual((done["installed"], done["removed"], done["springboard"], done["recovered"]),
                         (None, "Demo", "not restarted", False))
        self.assertEqual(list((self.root / "private/var/jb/usr/lib/TweakInject").iterdir()), [])
        self.assertEqual(restart.call_count, 1)

    def test_removing_a_tweak_in_safe_mode_ends_safe_mode(self):
        folder = self.root / "private/var/jb/usr/lib/TweakInject"
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "Demo.dylib").write_bytes(b"x")
        (folder / "Demo.plist").write_bytes(b'{ Filter = { Bundles = ( "com.apple.springboard" ); }; }')
        (self.root / "private/var/idroid").mkdir(parents=True, exist_ok=True)
        (self.root / "private/var/idroid/safe-mode.txt").write_text("crashes=2\n")
        with patch.object(panel, "run_command", return_value={"result": "exit 1", "code": 1, "output": ""}), \
                patch.object(panel, "restart_springboard", return_value=True), \
                patch.object(panel, "recover_springboard", return_value=True) as recover, \
                patch.object(panel, "watch_springboard", return_value="crashed"):
            done = panel.remove_tweak("Demo", None, self.data, self.root)
        self.assertEqual(done["springboard"], "restarted")
        self.assertEqual(recover.call_count, 1)

    def test_safe_mode_that_never_ends_is_not_called_recovered(self):
        (self.root / "private/var/idroid").mkdir(parents=True, exist_ok=True)
        with patch.object(panel, "restart_springboard", return_value=True) as restart, \
                patch.object(panel, "guest_processes", return_value=[7]), \
                patch.object(panel, "springboard_answers", return_value=True), patch.object(panel.time, "sleep"), \
                patch.object(panel.time, "monotonic", side_effect=iter(range(0, 10000, 3)).__next__), \
                patch.object(panel, "watch_springboard", return_value="loaded"):
            self.assertFalse(panel.recover_springboard(None, self.root, self.data))
        self.assertEqual(restart.call_count, 4)
        with patch.object(panel, "restart_springboard", return_value=False):
            self.assertFalse(panel.recover_springboard(None, self.root, self.data))  # iOS is not up

    def _proc(self, processes):
        proc = self.data / "proc"
        if proc.exists():
            import shutil
            shutil.rmtree(proc)
        for pid, (name, maps) in processes.items():
            (proc / str(pid)).mkdir(parents=True)
            (proc / str(pid) / "comm").write_text(name + "\n")
            (proc / str(pid) / "maps").write_text(maps)
        (proc / "self").mkdir(parents=True, exist_ok=True)
        return str(proc)

    def test_watch_springboard(self):
        mapped = "31-32 r-xp 0 fe:10 1 /data/root/private/var/jb/usr/lib/TweakInject/Demo.dylib\n"
        clock = [0.0]
        now = lambda: clock[0]

        def run(steps, tweak="Demo"):
            # steps: what the process table holds at each look, a quarter second apart.
            clock[0] = 0.0
            looks = iter(steps)
            state = {"proc": self._proc(steps[0])}

            def sleep(seconds):
                clock[0] += seconds
                following = next(looks, None)
                if following is not None:
                    state["proc"] = self._proc(following)

            next(looks)
            return panel.watch_springboard([5], tweak, settle=1.0, timeout=5.0, proc=state["proc"],
                                           data=self.data, now=now, sleep=sleep, answers=lambda data=None: alive[0])

        alive = [True]

        old, new, bare = {5: ("SpringBoard", "")}, {9: ("SpringBoard", mapped)}, {9: ("SpringBoard", "")}
        self.assertEqual(run([old, new]), "loaded")
        self.assertEqual(run([old, bare]), "not loaded")
        self.assertEqual(run([old, bare], tweak=None), "loaded")
        self.assertEqual(run([old]), "not restarted")
        self.assertEqual(run([old, new, {}, {11: ("SpringBoard", mapped)}]), "crashed")
        self.assertEqual(run([old, new, {11: ("SpringBoard", mapped)}, {13: ("SpringBoard", "")}]), "crashed")
        # Up, the tweak in it, but it answers nothing: stuck while starting.
        alive[0] = False
        self.assertEqual(run([old, new]), "hung")
        alive[0] = True
        note = self.root / "private/var/idroid/safe-mode.txt"
        note.write_text("crashes=2\n")
        self.assertEqual(run([old, bare]), "crashed")
        # A restart that ends a safe mode from before: the note is old until ikernel takes the
        # reset file (and removes the note just after).
        marker = self.root / "private/var/idroid/safe-mode-reset"
        self.assertEqual(panel.leave_safe_mode(self.root, self.data), marker)
        self.assertTrue(marker.exists())
        clock[0] = 0.0
        looks = iter([old, new, new, new, new, new, new, new])
        state = {"proc": self._proc(old)}

        def sleep(seconds):
            clock[0] += seconds
            following = next(looks, None)
            if following is not None:
                state["proc"] = self._proc(following)
            if clock[0] >= 0.5 and marker.exists():
                marker.unlink()
            if clock[0] >= 0.75 and note.exists():
                note.unlink()

        next(looks)
        self.assertEqual(panel.watch_springboard([5], "Demo", settle=1.0, timeout=5.0, proc=state["proc"], data=self.data,
                                                 now=now, sleep=sleep, answers=lambda data=None: True, leaving=marker), "loaded")
        self.assertIsNone(panel.leave_safe_mode(self.root, self.data))

    def test_stacks(self):
        app = self.data / "root/Applications/Notes.app"
        app.mkdir(parents=True)
        import plistlib as pl
        (app / "Info.plist").write_bytes(pl.dumps({"CFBundleIdentifier": "com.apple.mobilenotes"}))
        proc = self._proc({7: ("SpringBoard", ""), 8: ("MobileNotes", f"1-2 r-xp 0 fe:10 1 {app}/MobileNotes\n"),
                           9: ("kayokod", "")})
        sent = []

        def kill(pid, sig):
            sent.append((pid, sig))
            file = self.root / f"private/var/idroid/stacks/{pid}.txt"
            file.write_text(f"ikernel: thread 12 (/x pid 3): in a call pc 0x1 lr 0x2 x16 -31 x0 0x0 x1 0x0 x2 0x0\n"
                            f"  frame  0 0x1 libsystem_kernel.dylib + 0x10\n"
                            f"ikernel: thread {pid} main (/x pid 3): running pc 0x5 lr 0x6 x16 0 x0 0x0 x1 0x0 x2 0x0\n"
                            f"  frame  0 0x5 Atria.dylib + 0x40\n  frame  1 0x6 SpringBoardHome + 0x99\n")

        got = panel.read_stacks(None, None, self.root, proc, wait=2.0, kill=kill)
        self.assertEqual(sent, [(7, 30)])
        main = got["processes"][0]["threads"][0]
        self.assertEqual((main["main"], main["state"], main["frames"]),
                         (True, "running", ["0x5 Atria.dylib + 0x40", "0x6 SpringBoardHome + 0x99"]))
        self.assertFalse((self.root / "private/var/idroid/stacks/7.txt").exists())
        self.assertEqual(panel.read_stacks("com.apple.mobilenotes", None, self.root, proc, wait=2.0, kill=kill)["processes"][0]["process"], 8)
        self.assertEqual(panel.read_stacks(None, "kayokod", self.root, proc, wait=2.0, kill=kill)["processes"][0]["process"], 9)
        with self.assertRaises(ValueError):
            panel.read_stacks("com.example.none", None, self.root, proc, wait=2.0, kill=kill)

    def test_stacks_and_log_default_to_the_systems_home_screen(self):
        # An Apple TV runs PineBoard and an Apple Vision Pro SurfBoard, not SpringBoard.
        for program, bundle in (("PineBoard", "com.apple.PineBoard"), ("SurfBoard", "com.apple.SurfBoard")):
            proc = self._proc({21: (program, ""), 22: ("backboardd", "")})
            self.assertEqual(panel.home_bundle(proc), bundle)
            self.assertEqual(panel.bundle_processes(bundle, proc), [21])
            sent = []

            def kill(pid, sig):
                sent.append(pid)
                (self.root / f"private/var/idroid/stacks/{pid}.txt").write_text(
                    f"ikernel: thread {pid} main (/x pid 3): running pc 0x5 lr 0x6 x16 0 x0 0x0 x1 0x0 x2 0x0\n  frame  0 0x5 X + 0x1\n")

            self.assertEqual(panel.read_stacks(None, None, self.root, proc, wait=2.0, kill=kill)["processes"][0]["process"], 21)
            self.assertEqual(sent, [21])
        self.assertEqual(panel.home_bundle(self._proc({5: ("SpringBoard", "")})), "com.apple.springboard")
        self.assertEqual(panel.home_bundle(self._proc({})), "com.apple.springboard")

    def test_a_tweak_that_hangs_springboard_is_taken_out_and_springboard_ended(self):
        dylib = b"\xca\xfe\xba\xbe" + b"\0" * 64
        plist = b'{ Filter = { Bundles = ( "com.apple.springboard" ); }; }'
        logs = self.root / "private/var/idroid/logs"
        logs.mkdir()
        (logs / "com.apple.springboard.log").write_text("Hello world, SpringBoard!\n")
        ended = []
        marker = self.root / "private/var/idroid/safe-mode-reset"
        with patch.object(panel, "restart_springboard", return_value=True), \
                patch.object(panel, "guest_processes", return_value=[7]), \
                patch.object(panel.os, "kill", lambda pid, sig: (ended.append((pid, sig)), marker.unlink())), \
                patch.object(panel.time, "sleep"), \
                patch.object(panel, "watch_springboard", side_effect=["hung", "loaded"]), patch.object(panel.os, "chown"):
            done = panel.install_tweak("Demo", dylib, plist, None, self.data, self.root)
        self.assertEqual((done["removed"], done["springboard"], done["recovered"]), ("Demo", "hung", True))
        self.assertEqual(done["log"], ["Hello world, SpringBoard!"])
        self.assertEqual(ended, [(7, panel.signal.SIGKILL)])

    def test_springboard_answers(self):
        said = iter([None, "0", "412"])
        with patch.object(panel, "_ask_installd", lambda *a, **k: next(said)):
            self.assertTrue(panel.springboard_answers(tries=3, wait=0))
        with patch.object(panel, "_ask_installd", lambda *a, **k: None):
            self.assertFalse(panel.springboard_answers(tries=2, wait=0))

    def test_tweaks_loaded_reads_the_process_table(self):
        proc = self._proc({3: ("SpringBoard", "a /x/TweakInject/Demo.dylib\n"), 4: ("Preferences", "a /x/TweakInject/Other.dylib\n"),
                           5: ("launchd", "a /usr/lib/dyld\n")})
        self.assertEqual(panel.tweaks_loaded(["Demo", "Other", "None"], proc=proc),
                         {"Demo": ["SpringBoard"], "Other": ["Preferences"], "None": []})
        self.assertEqual(panel.guest_processes("SpringBoard", proc), [3])

    def test_read_log(self):
        logs = self.root / "private/var/idroid/logs"
        logs.mkdir()
        (logs / "com.example.app.log").write_text("".join(f"line {i}\n" for i in range(300)) + "Demo: hooked\n")
        (logs / "com.example.app.previous.log").write_text("before\n")
        got = panel.read_log("com.example.app", 2, None, False, self.root)
        self.assertEqual((got["lines"], got["started"]), (["line 299", "Demo: hooked"], True))
        self.assertEqual(panel.read_log("com.example.app", 50, "Demo", False, self.root)["lines"], ["Demo: hooked"])
        self.assertEqual(panel.read_log("com.example.app", 50, None, True, self.root)["lines"], ["before"])

    def test_debug_app(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            server = d / "server"
            server.write_text('#!/bin/sh\n[ "$1" = 13 ] && echo "error: a debugger is attached to it already" && exit 1\n'
                              'echo "listening 4321"; echo "$@" > "$(dirname "$0")/asked"\n')
            server.chmod(0o755)
            running = []
            with patch.object(panel, "bundle_processes", lambda bundle, proc="/proc": list(running)), \
                    patch.object(panel, "kill_app", lambda *a: running.clear()), \
                    patch.object(panel, "_send_app_command", lambda command, fifo=None: running.append(12) or command == b"-debug com.a.b\n"):
                with self.assertRaisesRegex(ValueError, "is not running"):
                    panel.debug_app("com.a.b", program=server, data=d)
                self.assertEqual(panel.debug_app("com.a.b", True, program=server, data=d), {"process": 12, "port": 4321})
                time.sleep(0.2)
                self.assertEqual((d / "asked").read_text(), "12 0 wait\n")
                asked = []  # a start SpringBoard drops is asked for again
                with patch.object(panel, "_send_app_command", lambda command, fifo=None: asked.append(command) or len(asked) < 2 or running.append(12) or True):
                    self.assertEqual(panel.debug_app("com.a.b", True, program=server, data=d, waits=(0.2, 1))["process"], 12)
                    self.assertEqual(len(asked), 2)
                running[:] = [13]
                with self.assertRaisesRegex(ValueError, "^a debugger is attached to it already$"):
                    panel.debug_app("com.a.b", program=server, data=d)

    def test_follow_log(self):
        panel.log_folder(self.root).mkdir(parents=True, exist_ok=True)
        file = panel.log_folder(self.root) / "com.example.app.log"
        file.write_bytes("one\n你".encode()[:-1])
        got = panel.read_log("com.example.app", root=self.root, since=0)
        self.assertEqual((got["text"], got["size"], got["again"]), ("one\n", 4, False))  # (not half a character)
        with open(file, "ab") as f:
            f.write("你".encode()[-1:] + b"\n")
        got = panel.read_log("com.example.app", root=self.root, since=got["size"], run=got["run"])
        self.assertEqual((got["text"], got["size"], got["again"]), ("你\n", 8, False))
        # The app starts again: its log is another file, however long.
        file.rename(file.with_name("com.example.app.previous.log"))
        file.write_text("a longer first line\n")
        got = panel.read_log("com.example.app", root=self.root, since=got["size"], run=got["run"])
        self.assertEqual((got["text"], got["again"]), ("a longer first line\n", True))
        self.assertEqual(panel.read_log("com.example.none", 50, None, False, self.root), {"bundle": "com.example.none", "lines": [], "started": False})
        with self.assertRaises(ValueError):
            panel.read_log("../x", 50, None, False, self.root)

    def test_trim_logs_keeps_the_end(self):
        logs = self.root / "private/var/idroid/logs"
        logs.mkdir()
        (logs / "a.log").write_text("".join(f"line {i}\n" for i in range(1000)))
        (logs / "b.log").write_text("short\n")
        with open(logs / "a.log", "ab") as writer:  # as ikernel holds it
            panel.trim_logs(self.root, limit=2000, keep=200)
            writer.write(b"after\n")
        text = (logs / "a.log").read_text()
        self.assertTrue(text.startswith("[Carryseed cut the log here]\n"))
        self.assertTrue(text.endswith("line 999\nafter\n"))
        self.assertLess(len(text), 300)
        self.assertEqual((logs / "b.log").read_text(), "short\n")

    def test_no_tweaks_without_packages(self):
        (self.data / "packages.json").write_text("{}")
        with self.assertRaises(ValueError):
            panel.install_tweak("Demo", b"\xca\xfe\xba\xbe", b'{ Filter = { Bundles = ( "a.b" ); }; }', None, self.data, self.root)

    def test_nothing_reaches_packages_that_are_off(self):
        # Off in Settings > Packages, still installed: the commands leave /var/jb alone.
        (self.data / "packages.json").write_text(json.dumps(
            {"installed": True, "scheme": "rootless", "sileo": False, "tweaks": False}))
        self.assertIsNone(panel._jb_prefix(self.data))
        with self.assertRaisesRegex(ValueError, "packages are off"):
            panel.install_tweak("Demo", b"\xca\xfe\xba\xbe", b'{ Filter = { Bundles = ( "a.b" ); }; }', None, self.data, self.root)
        with self.assertRaisesRegex(ValueError, "packages are off"):
            panel.run_command(["/var/jb/usr/bin/sh", "-c", "true"], data=self.data)
        with self.assertRaisesRegex(ValueError, "packages are off"):
            panel.run_command(["/private/var/jb/usr/bin/sh"], data=self.data)
        with self.assertRaisesRegex(ValueError, "packages are off"):
            panel.install_deb(b"!<arch>\n", None, self.data, self.root)
        self.assertEqual(panel.list_tweaks(self.data, self.root), [])
        self.assertFalse(any((self.root / "private/var/jb/usr/lib/TweakInject").iterdir()))

    def test_no_loose_tweaks_with_tweaks_off(self):
        (self.data / "packages.json").write_text(json.dumps(
            {"installed": True, "scheme": "rootless", "sileo": True, "tweaks": False}))
        self.assertEqual(panel._jb_prefix(self.data), "/var/jb")
        with self.assertRaisesRegex(ValueError, "tweaks are off"):
            panel.install_tweak("Demo", b"\xca\xfe\xba\xbe", b'{ Filter = { Bundles = ( "a.b" ); }; }', None, self.data, self.root)

    def test_development_is_off_unless_the_device_was_started_with_it(self):
        with patch.dict(panel.os.environ, {"IDROID_PACKAGES": "sileo,tweaks"}):
            self.assertFalse(panel.develop_enabled())
        with patch.dict(panel.os.environ, {"IDROID_PACKAGES": "sileo,tweaks,develop"}):
            self.assertTrue(panel.develop_enabled())


class PasteTests(unittest.TestCase):
    PNG = b"\x89PNG\r\n\x1a\nimage"

    def post_paste(self, payload):
        handler = panel.make_handler(panel.PanelBridge("127.0.0.1", 27042), None)
        body = json.dumps(payload).encode()
        request = (b"POST /api/paste HTTP/1.0\r\nHost: localhost\r\n"
                   b"Content-Type: application/json\r\nContent-Length: " + str(len(body)).encode()
                   + b"\r\n\r\n" + body)
        connection = Mock()
        connection.makefile.return_value = io.BytesIO(request)
        handler(connection, ("127.0.0.1", 1234), None)
        response = b"".join(call.args[0] for call in connection.sendall.call_args_list)
        return response.split(b"\r\n\r\n", 1)

    def test_image_is_left_for_the_daemon_and_asked_for(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "root/private/var/idroid"
            folder.mkdir(parents=True)

            def ask(command, answer, fifo, data, wait):
                self.assertEqual((command, answer), (b"-paste-image\n", "paste-result"))
                self.assertEqual((folder / "paste-image").read_bytes(), self.PNG)
                self.assertEqual(stat.S_IMODE((folder / "paste-image").stat().st_mode), 0o600)
                return "ok"

            with patch.object(panel, "_ask_installd", side_effect=ask):
                self.assertEqual(panel.paste_image(self.PNG, data=tmp), "ok")
            with patch.object(panel, "_ask_installd", return_value=None):
                self.assertEqual(panel.paste_image(self.PNG, data=tmp), "iOS does not answer")

    def test_only_a_png_of_a_bounded_size(self):
        for bad in (b"", b"GIF89a", "text", self.PNG + bytes(panel.PASTE_IMAGE_LIMIT)):
            with self.assertRaises(ValueError):
                panel.paste_image(bad, data="/nonexistent")

    def test_endpoint_takes_an_image_or_text(self):
        with patch.object(panel, "paste_image", return_value="ok") as image, \
             patch.object(panel, "paste_text", return_value="ok") as text:
            headers, body = self.post_paste({"image": base64.b64encode(self.PNG).decode()})
            self.assertTrue(headers.startswith(b"HTTP/1.1 200"))
            self.assertEqual(json.loads(body), {"result": "ok"})
            image.assert_called_once_with(self.PNG)
            text.assert_not_called()
            headers, _ = self.post_paste({"text": "https://example.invalid/"})
            self.assertTrue(headers.startswith(b"HTTP/1.1 200"))
            text.assert_called_once_with("https://example.invalid/")

    def test_malformed_image_is_rejected(self):
        with patch.object(panel, "paste_image") as image:
            headers, _ = self.post_paste({"image": "not base64!"})
        self.assertTrue(headers.startswith(b"HTTP/1.1 400"))
        image.assert_not_called()


class SetupTests(unittest.TestCase):
    def test_ipad_download_plan(self):
        spec = importlib.util.spec_from_file_location("fetch", Path(__file__).with_name("fetch-firmware.py"))
        fetch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fetch)
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(sys, "argv", ["fetch", "--device", "iPad14,1", "--out", tmp]),
            patch.object(fetch, "parse_zip_plan", return_value=[]) as plan,
            patch("builtins.print"),
        ):
            self.assertEqual(fetch.main(), 0)
        plan.assert_called_once_with(
            "https://updates.cdn-apple.com/2026FallFCS/3817acb0-03ca-45b0-9e74-e37622c5d7a6/"
            "iPad_Fall_2021_27.2.1_24B156_Restore.ipsw",
            {
                "Firmware/all_flash/DeviceTree.j310ap.im4p": 40094,
                "141-08824-252.dmg": 8965061,
                "141-09336-234.dmg.aea": 2415919104,
                "141-10472-224.dmg.aea": 8053063680,
            },
        )

    def test_download_progress(self):
        spec = importlib.util.spec_from_file_location("fetch", Path(__file__).with_name("fetch-firmware.py"))
        fetch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fetch)
        plan = [
            dict(name="Firmware/tree", basename="tree", usize=8, csize=4),
            dict(name="system", basename="system", usize=6, csize=6, method=0,
                 data=100, crc=zlib.crc32(b"abcdef")),
        ]
        response = io.BytesIO(b"cdef")
        response.status = 206
        response.headers = {"Content-Range": "bytes 102-105/200"}
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "tree").write_bytes(b"expanded")
            Path(tmp, "system.part").write_bytes(b"ab")
            with (
                patch.object(sys, "argv", ["fetch", "--out", tmp]),
                patch.object(fetch, "parse_zip_plan", return_value=plan),
                patch.object(fetch.urllib.request, "urlopen", return_value=response) as request,
                patch.object(fetch.time, "monotonic", return_value=1.0),
                patch.object(fetch, "publish") as report,
                patch("builtins.print"),
            ):
                self.assertEqual(fetch.main(), 0)
            self.assertEqual(request.call_args.args[0].get_header("Range"), "bytes=102-105")
            self.assertEqual(Path(tmp, "system").read_bytes(), b"abcdef")
            self.assertEqual([call.kwargs for call in report.call_args_list], [
                dict(done=4, total=10, detail="Firmware/tree"),
                dict(done=10, total=10, detail="system"),
            ])

    def test_tail_range_is_explicit(self):
        spec = importlib.util.spec_from_file_location("fetch", Path(__file__).with_name("fetch-firmware.py"))
        fetch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fetch)
        probe = io.BytesIO(b"P")
        probe.status = 206
        probe.headers = {"Content-Range": "bytes 0-0/1000"}
        tail = io.BytesIO(b"Z" * 10)
        tail.status = 206
        tail.headers = {"Content-Range": "bytes 990-999/1000"}
        with patch.object(fetch.urllib.request, "urlopen", side_effect=[probe, tail]) as request:
            data = fetch.http_range("https://example.invalid/os.ipsw", 0, tail=10)
        self.assertEqual(data, b"Z" * 10)
        ranges = [call.args[0].get_header("Range") for call in request.call_args_list]
        self.assertEqual(ranges, ["bytes=0-0", "bytes=990-999"])

    def test_setup(self):
        bridge = panel.PanelBridge("127.0.0.1", 27042)
        handler = panel.make_handler(bridge, None)

        def get():
            sock = Mock()
            sock.makefile.return_value = io.BytesIO(b"GET /api/setup HTTP/1.0\r\n\r\n")
            handler(sock, ("127.0.0.1", 1234), None)
            response = b"".join(call.args[0] for call in sock.sendall.call_args_list)
            self.assertTrue(response.startswith(b"HTTP/1.1 200"))
            return json.loads(response.split(b"\r\n\r\n", 1)[1])

        with tempfile.TemporaryDirectory() as tmp, patch.dict(
            os.environ, IDROID_SETUP_STATUS=str(Path(tmp) / "setup.json")
        ):
            self.assertEqual(get(), {"stage": "boot", "ready": False})
            progress = dict(done=5_000_000_000, total=10_000_000_000, detail="system")
            publish("download", "iPhone14,7", True, **progress)
            self.assertEqual(get(), dict(progress, stage="download", device="iPhone14,7",
                                         firstRun=True, ready=False))
            publish("boot", "iPhone14,7", False)
            bridge.connected = True
            self.assertFalse(get()["ready"])
            bridge.frames = 1
            self.assertEqual(get(), dict(stage="boot", device="iPhone14,7", firstRun=False, ready=True))
            bridge.connected = False
            self.assertFalse(get()["ready"])


def macho(cryptid):
    """Synthetic mach_header_64 followed by LC_ENCRYPTION_INFO_64."""
    header = struct.pack("<8I", 0xFEEDFACF, 0x100000C, 0, 2, 1, 24, 0, 0)
    return header + struct.pack("<6I", 0x2C, 24, 0, 0, cryptid, 0)


def macho32(cryptid):
    header = struct.pack("<7I", 0xFEEDFACE, 12, 0, 2, 1, 20, 0)
    return header + struct.pack("<5I", 0x21, 20, 0, 0, cryptid)


def fat_macho(first, second, wide=False):
    """Wrap two synthetic slices in a big-endian universal header."""
    fmt = ">IIQQ8x" if wide else ">IIII4x"
    offset = 8 + 2 * struct.calcsize(fmt)
    header = struct.pack(">II", 0xCAFEBABF if wide else 0xCAFEBABE, 2)
    header += struct.pack(fmt, 12, 0, offset, len(first))
    header += struct.pack(fmt, 0x100000C, 0, offset + len(first), len(second))
    return header + first + second


class InstallTests(unittest.TestCase):
    encrypted_message = ("This app is encrypted by the App Store and cannot run in Carryseed. "
                         "Install an unencrypted (decrypted or self-built) .ipa.")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.out = Path(temp.name)
        self.app = self.out / "Payload/X.app"

    def test_extract(self):
        data = ipa({
            "Payload/X.app/Info.plist": plistlib.dumps({"CFBundleIdentifier": "dev.test.x"},
                                                      fmt=plistlib.FMT_BINARY),
            "Payload/X.app/X": b"binary",
            "Payload/X.app/sub/link": "../X",
            "Payload/._X.app": b"",
            "Payload/X.app/__MACOSX/file": b"",
            "ignored": b"",
        })
        self.assertEqual(panel.extract_ipa(data, self.out), ("X.app", "dev.test.x"))
        self.assertEqual((self.app / "X").stat().st_mode & 0o777, 0o755)
        self.assertTrue((self.app / "sub/link").is_symlink())
        self.assertEqual((self.app / "sub/link").read_bytes(), b"binary")
        self.assertFalse((self.app / "__MACOSX").exists())
        self.assertFalse((self.out / "ignored").exists())

    def test_extract_leading_dot(self):
        # Members spelled ./Payload/... are the payload too, under the same checks.
        data = ipa({
            "./Payload/": b"",
            "./Payload/X.app/Info.plist": plistlib.dumps({"CFBundleIdentifier": "dev.test.x"},
                                                        fmt=plistlib.FMT_BINARY),
            "./Payload/X.app/X": b"binary",
            "././Payload/X.app/sub/link": "../X",
            "./Payload/X.app/abs": "/etc/passwd",
            "./Payload/._X.app": b"",
            "./Payload/X.app/__MACOSX/file": b"",
            "./ignored": b"",
        })
        self.assertEqual(panel.extract_ipa(data, self.out), ("X.app", "dev.test.x"))
        self.assertEqual((self.app / "X").read_bytes(), b"binary")
        self.assertEqual((self.app / "X").stat().st_mode & 0o777, 0o755)
        self.assertEqual((self.app / "sub/link").read_bytes(), b"binary")
        self.assertFalse((self.app / "abs").exists())
        self.assertFalse((self.app / "__MACOSX").exists())
        self.assertEqual(sorted(p.name for p in self.out.iterdir()), ["Payload"])
        self.assertEqual(sorted(p.name for p in (self.out / "Payload").iterdir()), ["X.app"])

    def test_leading_dot_traversal(self):
        for name in ("./Payload/../../bad", "./Payload/X.app/../../../bad"):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as out:
                with self.assertRaises(ValueError):
                    panel.extract_ipa(ipa({"Payload/X.app/X": b"", name: b"bad"}), Path(out) / "ipa")
                self.assertFalse(any(p.name == "bad" for p in Path(out).rglob("*")))
        # Not under Payload/ at all once the ./ is gone: left out, like any other member.
        with tempfile.TemporaryDirectory() as out:
            panel.extract_ipa(ipa({"Payload/X.app/X": b"", "./../Payload/X.app/bad": b"bad"}), Path(out) / "ipa")
            self.assertFalse(any(p.name == "bad" for p in Path(out).rglob("*")))

    def test_other_system(self):
        def app(*platforms):
            return ipa({"Payload/X.app/Info.plist": plistlib.dumps({
                "CFBundleIdentifier": "dev.test.x", "CFBundleSupportedPlatforms": list(platforms)}),
                "Payload/X.app/X": b"binary"})
        cases = [("iPhone OS", ["iPhoneOS"], None), ("xrOS", ["iPhoneOS"], None), ("visionOS", ["XROS"], None),
                 ("Watch OS", ["WatchOS"], None), ("Apple TVOS", ["AppleTVOS"], None), ("Unknown", ["XROS"], None),
                 ("iPhone OS", [], None), ("iPhone OS", ["MacOSX", "iPhoneOS"], None),
                 ("iPhone OS", ["XROS"], "made for visionOS, and this device runs iOS"),
                 ("Apple TVOS", ["iPhoneOS"], "made for iOS, and this device runs tvOS"),
                 ("iPhone OS", ["iPhoneSimulator"], "a build for Xcode's Simulator")]
        for n, (system, platforms, why) in enumerate(cases):
            with self.subTest(system=system, platforms=platforms):
                if why is None:
                    panel.extract_ipa(app(*platforms), self.out / str(n), system)
                else:
                    with self.assertRaisesRegex(panel.OtherSystem, why):
                        panel.extract_ipa(app(*platforms), self.out / str(n), system)

    def test_encrypted_main(self):
        data = ipa({"Payload/X.app/Info.plist": plistlib.dumps({"CFBundleExecutable": "Runner"}),
                    "Payload/X.app/Runner": macho(1)})
        with self.assertRaises(panel.EncryptedIPA) as error:
            panel.extract_ipa(data, self.out)
        self.assertEqual(str(error.exception), self.encrypted_message)

    def test_encrypted_nested_code(self):
        for path in ("Frameworks/X.framework/X", "PlugIns/Widget.appex/Widget"):
            with self.subTest(path=path):
                data = ipa({"Payload/X.app/X": macho(0), "Payload/X.app/" + path: macho(1)})
                with self.assertRaises(panel.EncryptedIPA) as error:
                    panel.extract_ipa(data, self.out / path)
                self.assertEqual(str(error.exception), self.encrypted_message + " Encrypted: " + path)

    def test_encrypted_fat_slice(self):
        for wide in (False, True):
            with self.subTest(wide=wide), self.assertRaises(panel.EncryptedIPA):
                binary = fat_macho(macho32(0), macho(1), wide)
                panel.extract_ipa(ipa({"Payload/X.app/X": binary}), self.out / str(wide))

    def test_encrypted_32_bit(self):
        with self.assertRaises(panel.EncryptedIPA):
            panel.extract_ipa(ipa({"Payload/X.app/X": macho32(1)}), self.out)

    def test_truncated_macho(self):
        # The next slice's magic must not be read as the missing cryptid.
        short = fat_macho(macho32(0)[:-4], macho(0), wide=True)
        data = ipa({"Payload/X.app/X": macho(1)[:-1],
                    "Payload/X.app/Frameworks/bad": b"garbage",
                    "Payload/X.app/Frameworks/short": short,
                    "Payload/X.app/Frameworks/past-end": fat_macho(macho32(0), macho(1))[:-1]})
        self.assertEqual(panel.extract_ipa(data, self.out), ("X.app", None))

    def test_files_put_list_and_delete(self):
        group = self.out / "root/private/var/mobile/Containers/Shared/AppGroup/A"
        storage = group / "File Provider Storage"
        storage.mkdir(parents=True)
        (self.out / "root/Applications/Files.app").mkdir(parents=True)
        (group / ".com.apple.mobile_container_manager.metadata.plist").write_bytes(
            plistlib.dumps({"MCMMetadataIdentifier": "group.com.apple.FileProvider.LocalStorage"}))

        def ask(head, body=b""):
            sock = Mock()
            sock.makefile.return_value = io.BytesIO(
                f"{head} HTTP/1.0\r\nHost: localhost\r\nContent-Length: {len(body)}\r\n".encode()
                + b"Content-Type: " + (b"application/json" if body[:1] == b"{" else b"application/octet-stream")
                + b"\r\n\r\n" + body)
            panel.make_handler(None, None)(sock, ("127.0.0.1", 1234), None)
            return b"".join(call.args[0] for call in sock.sendall.call_args_list).split(b"\r\n\r\n", 1)[1]

        with patch.object(panel, "DATA", self.out), \
                patch.object(panel.devicefiles, "MOBILE", os.getuid()), patch.object(panel.devicefiles.os, "chown"), \
                patch.object(panel.devicefiles.os, "fchown"), patch.object(panel.devicefiles, "KEEP_FREE", 0):
            self.assertEqual(json.loads(ask("POST /api/files/put?place=files&path=a/b%20c.txt", b"hello")), {"name": "b c.txt"})
            self.assertEqual(json.loads(ask("POST /api/files/put?place=files&path=a/b%20c.txt", b"again")), {"name": "b c 2.txt"})
            self.assertEqual(ask("GET /api/files/get?place=files&path=a/b%20c.txt"), b"hello")
            self.assertEqual([e["name"] for e in json.loads(ask("GET /api/files/list?place=files&path=a"))["entries"]],
                             ["b c 2.txt", "b c.txt"])
            self.assertEqual(json.loads(ask("POST /api/files/delete", b'{"place": "files", "path": "a"}')), {"ok": True})
            self.assertIn(b"no such file", ask("GET /api/files/get?place=files&path=a/b%20c.txt"))
        self.assertEqual(list(storage.iterdir()), [])

    def test_encrypted_upload(self):
        body = ipa({"Payload/X.app/X": macho(1)}).getvalue()
        sock = Mock()
        sock.makefile.return_value = io.BytesIO(
            b"POST /api/install HTTP/1.0\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\n"
            + f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
        with patch.object(panel, "DATA", self.out):
            panel.make_handler(None, None)(sock, ("127.0.0.1", 1234), None)
            self.assertEqual(list(panel.inbox().iterdir()), [])
        response = b"".join(call.args[0] for call in sock.sendall.call_args_list)
        self.assertTrue(response.startswith(b"HTTP/1.1 400"))
        self.assertEqual(json.loads(response.split(b"\r\n\r\n", 1)[1]), {"error": self.encrypted_message})
        # (An upload's connection ends with its answer, which says so: a client that keeps it for
        # its next request finds it closed.)
        self.assertIn(b"\r\nConnection: close\r\n", response)

    def test_tracked_install(self):
        data = ipa({"Payload/X.app/Info.plist": plistlib.dumps({"CFBundleIdentifier": "dev.test.x"}),
                    "Payload/X.app/X": macho(0)})
        with patch.object(panel, "DATA", self.out):
            inbox = panel.inbox()
            inbox.mkdir(parents=True)
            os.mkfifo(inbox / ".wake")  # No reader until the guest boots.
            job = panel.queue_ipa(data, len(data.getvalue()))
            entry = job["entry"]
            self.assertEqual(job["bundle"], "dev.test.x")
            self.assertTrue((inbox / entry / "Payload/X.app").is_dir())
            self.assertTrue((self.out / "root/private/var/idroid/install-jobs" / entry).is_file())
            self.assertEqual(panel.install_result(entry), {"state": "pending"})
            receipt = inbox / ".results" / entry
            receipt.parent.mkdir()
            receipt.write_text("registering\n")
            self.assertFalse(panel.install_result(entry)["done"])
            receipt.write_text("invalid\nfirst\nsecond")
            self.assertEqual(panel.install_result(entry),
                             {"state": "invalid", "detail": "first\nsecond", "done": True})

    def test_traversal(self):
        with self.assertRaises(ValueError):
            panel.extract_ipa(ipa({"Payload/X.app/X": b"", "Payload/../../bad": b""}), self.out)

    def test_unsafe_links(self):
        data = ipa({"Payload/X.app/X": b"", "Payload/X.app/abs": "/etc/passwd",
                    "Payload/X.app/chain": "escape", "Payload/X.app/escape": "../outside",
                    "Payload/outside": b""})
        panel.extract_ipa(data, self.out)
        self.assertEqual(list(self.app.iterdir()), [self.app / "X"])

    def test_two_apps(self):
        with self.assertRaises(ValueError):
            panel.extract_ipa(ipa({"Payload/X.app/X": b"", "Payload/Y.app/Y": b""}), self.out)

    def test_no_payload(self):
        with self.assertRaises(ValueError):
            panel.extract_ipa(ipa({"X.app/X": b""}), self.out)



class TimeZoneTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "root"
        (self.root / "usr/share/zoneinfo.default/Europe").mkdir(parents=True)
        (self.root / "usr/share/zoneinfo.default/Europe/Paris").write_bytes(b"TZif")
        for d in ("private/var/db/timezone", "private/etc"):
            (self.root / d).mkdir(parents=True)
        (self.root / "private/var/db/timezone/localtime").symlink_to("/var/db/timezone/zoneinfo/UTC")
        self.saved = Path(self.tmp.name) / "timezone"

    def tearDown(self):
        self.tmp.cleanup()

    def test_sets_both_links_and_saves(self):
        self.assertTrue(panel.set_time_zone("Europe/Paris", self.root, self.saved))
        for link in ("private/var/db/timezone/localtime", "private/etc/localtime"):
            self.assertEqual(os.readlink(self.root / link), "/var/db/timezone/zoneinfo/Europe/Paris")
        self.assertEqual(self.saved.read_text(), "Europe/Paris\n")
        self.assertFalse(panel.set_time_zone("Europe/Paris", self.root, self.saved))

    def test_rejects_unknown_and_bad_names(self):
        for zone in ("Mars/Olympus", "../etc", "Europe/../../x", "", None, "a b"):
            with self.assertRaises(ValueError):
                panel.set_time_zone(zone, self.root, self.saved)
        self.assertFalse(self.saved.exists())

    def test_no_reader_is_not_announced(self):
        fifo = Path(self.tmp.name) / "fifo"
        os.mkfifo(fifo)
        self.assertFalse(panel.announce_time_zone(fifo))

class OpenAppTests(unittest.TestCase):
    def test_writes_one_line_to_a_reader(self):
        with tempfile.TemporaryDirectory() as d:
            fifo = Path(d) / "fifo"
            os.mkfifo(fifo)
            self.assertFalse(panel.open_app("com.apple.calculator", fifo))
            r = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
            try:
                self.assertTrue(panel.open_app("com.apple.calculator", fifo))
                self.assertEqual(os.read(r, 100), b"com.apple.calculator\n")
            finally:
                os.close(r)

    def test_asking_the_helper(self):
        with tempfile.TemporaryDirectory() as d:
            fifo = Path(d) / "fifo"
            os.mkfifo(fifo)
            folder = Path(d) / "root/private/var/idroid"
            folder.mkdir(parents=True)
            # iOS is not up: nobody reads the commands.
            self.assertIsNone(panel.front_app(fifo, d, wait=0.2))
            self.assertEqual(panel.paste_text("hello", fifo, d, wait=0.2), "iOS does not answer")
            with self.assertRaises(ValueError):
                panel.paste_text("", fifo, d)
            with self.assertRaises(ValueError):
                panel.paste_text("x" * 65537, fifo, d)
            r = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
            try:
                # An answer left by an earlier request is not taken for this one's.
                (folder / "front-app").write_text("com.apple.Maps")
                self.assertIsNone(panel.front_app(fifo, d, wait=0.2))
                self.assertEqual(os.read(r, 64), b"-front\n")

                def answer(name, text):
                    def run():
                        while not os.read(r, 64):  # the command (nothing while nobody writes)
                            time.sleep(0.01)
                        (folder / name).write_text(text)
                    return run

                os.set_blocking(r, True)
                helper = threading.Thread(target=answer("front-app", "com.apple.Preferences\n"))
                helper.start()
                self.assertEqual(panel.front_app(fifo, d, wait=3), "com.apple.Preferences")
                helper.join()
                for said, result in (("com.a.b ok", "ok"), ("com.a.b not installed", "not installed"),
                                     ("com.other ok", None)):  # (the last: an answer to an earlier open)
                    helper = threading.Thread(target=answer("open-result", said))
                    helper.start()
                    self.assertEqual(panel.open_and_ask("com.a.b", fifo, d, wait=3), result)
                    helper.join()
                helper = threading.Thread(target=answer("paste-result", "ok"))
                helper.start()
                self.assertEqual(panel.paste_text("你好", fifo, d, wait=3), "ok")
                helper.join()
                self.assertEqual((folder / "paste-text").read_text(), "你好")
                self.assertEqual(stat.S_IMODE((folder / "paste-text").stat().st_mode), 0o600)
            finally:
                os.close(r)

    def test_restart_springboard(self):
        with tempfile.TemporaryDirectory() as d:
            fifo = Path(d) / "fifo"
            os.mkfifo(fifo)
            self.assertFalse(panel.restart_springboard(fifo))
            r = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
            try:
                self.assertTrue(panel.restart_springboard(fifo))
                self.assertEqual(os.read(r, 100), b"-respring\n")
            finally:
                os.close(r)

    def test_rejects_other_lines(self):
        for bundle in ("", "-timezone", "-respring", "-location 1 2 3", "a\nb", "a b", None, 3, "x" * 201):
            with self.assertRaises(ValueError):
                panel.open_app(bundle, "/nonexistent")


class InstalledAppTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "root"
        self.apps = self.root / "private/var/containers/Bundle/Application"
        self.fifo = Path(temp.name) / "fifo"
        os.mkfifo(self.fifo)

    def add_app(self, path, bundle, fmt=plistlib.FMT_XML, **fields):
        app = self.apps / path
        app.mkdir(parents=True)
        info = dict(CFBundleIdentifier=bundle, **fields)
        (app / "Info.plist").write_bytes(plistlib.dumps(info, fmt=fmt))
        return app

    def test_installed_apps(self):
        self.assertEqual(panel.installed_apps(self.root), [])
        app = self.add_app("A/X.app", "com.example.app", plistlib.FMT_BINARY,
                           CFBundleDisplayName="Zulu", CFBundleName="X",
                           CFBundleShortVersionString="1.2", CFBundleVersion="42")
        self.add_app("B/Y.app", "com.example.y", CFBundleName="alpha", CFBundleVersion=3)
        self.add_app("C/One.app", "com.example.one")
        self.add_app("C/Two.app", "com.example.two")
        (self.apps / "D").symlink_to(app.parent)
        (self.apps / "E/Broken.app").mkdir(parents=True)
        (self.apps / "E/Broken.app/Info.plist").write_bytes(b"broken")
        (self.apps / "F").mkdir()
        (self.apps / "F/Link.app").symlink_to(app)
        (self.apps / "G/Link.app").mkdir(parents=True)
        (self.apps / "G/Link.app/Info.plist").symlink_to(app / "Info.plist")
        self.add_app("H/Large.app", "com.example.large", extra="x" * (1024 * 1024))
        self.add_app("I/Invalid.app", 123)
        self.assertEqual(panel.installed_apps(self.root), [
            dict(bundle="com.example.y", name="alpha", version="", build=""),
            dict(bundle="com.example.app", name="Zulu", version="1.2", build="42"),
        ])

    def test_removable_system_apps_are_not_installed_apps(self):
        # fwprep stages them into bundle containers (tools/fwprep/data.go stageSystemApps).
        (self.root / "System/Library/AppPlaceholders/AppleTV.app").mkdir(parents=True)
        self.add_app("A/AppleTV.app", "com.apple.tv", CFBundleExecutable="AppleTV")
        # Not Apple's, whatever its name; and Apple's without a placeholder is an installed app.
        self.add_app("B/AppleTV.app", "com.example.tv", CFBundleName="Not TV")
        self.add_app("C/Other.app", "com.apple.other", CFBundleName="Other")
        self.assertEqual([a["bundle"] for a in panel.installed_apps(self.root)], ["com.example.tv", "com.apple.other"])
        with self.assertRaisesRegex(ValueError, "not an installed app"):
            panel.uninstall_app("com.apple.tv", self.fifo, self.root)

    def test_uninstall(self):
        self.add_app("A/Example.app", "com.example.app")
        self.assertEqual(panel.installed_apps(self.root)[0]["name"], "Example")
        self.assertFalse(panel.uninstall_app("com.example.app", self.fifo, self.root))
        r = os.open(self.fifo, os.O_RDONLY | os.O_NONBLOCK)
        try:
            self.assertTrue(panel.uninstall_app("com.example.app", self.fifo, self.root))
            self.assertEqual(os.read(r, 100), b"-uninstall com.example.app\n")
        finally:
            os.close(r)

    def test_rejects_uninstall(self):
        self.add_app(self.root / "Applications/System.app", "com.apple.system")
        self.apps.parent.parent.mkdir(parents=True)
        self.apps.parent.symlink_to(self.root / "Applications")
        self.add_app(self.root / "Applications/Application/A/System.app", "com.apple.system")
        with self.assertRaisesRegex(ValueError, "not an installed app"):
            panel.uninstall_app("com.apple.system", self.fifo, self.root)
        for bundle in ("", "-timezone", "a\nb", "a b", None, 3, "x" * 201):
            with self.assertRaisesRegex(ValueError, "expected a bundle identifier"):
                panel.uninstall_app(bundle, self.fifo, self.root)

    def test_app_routes(self):
        self.add_app("A/Example.app", "com.example.app")
        handler = panel.make_handler(None, None)

        def request(route, status, bundle=None, origin="localhost"):
            body = json.dumps({"bundle": bundle}).encode() if bundle else b""
            sock = Mock()
            sock.makefile.return_value = io.BytesIO(
                f"{route} HTTP/1.0\r\nHost: localhost\r\nOrigin: http://{origin}\r\n"
                f"Content-Type: application/json\r\nContent-Length: {len(body)}\r\n\r\n".encode() + body)
            handler(sock, ("127.0.0.1", 1234), None)
            response = b"".join(call.args[0] for call in sock.sendall.call_args_list)
            self.assertTrue(response.startswith(f"HTTP/1.1 {status} ".encode()))
            if status == 200:
                return json.loads(response.split(b"\r\n\r\n", 1)[1])

        with patch.object(panel, "DATA", self.root.parent):
            self.assertEqual(request("GET /api/apps", 200), {"apps": panel.installed_apps(self.root)})
            self.assertEqual(request("POST /api/uninstall", 200, "com.example.app"), {"queued": False})
            request("POST /api/uninstall", 400, "com.example.unknown")
            request("POST /api/uninstall", 403, "com.example.app", "other.example")


class LocationTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        d = Path(self.dir.name)
        self.ready = d / "home-ready"
        self.fifo = d / "open-app.fifo"
        os.mkfifo(self.fifo)
        self.proc = d / "proc"
        self.proc.mkdir()
        self.location = panel.Location(d / "location", self.fifo, self.ready, self.proc)

    def tearDown(self):
        self.dir.cleanup()

    def reader(self):
        return os.open(self.fifo, os.O_RDONLY | os.O_NONBLOCK)

    def test_parse(self):
        self.assertEqual(panel.Location.parse({"latitude": -33.86, "longitude": 151.2, "accuracy": 20}),
                         {"latitude": -33.86, "longitude": 151.2, "accuracy": 20.0})
        self.assertIsNone(panel.Location.parse({"off": True}))
        for bad in ({"latitude": 91, "longitude": 0}, {"latitude": 0}, {"latitude": "x", "longitude": 1},
                    {"latitude": 0, "longitude": 0, "accuracy": 0}, []):
            with self.assertRaises(ValueError):
                panel.Location.parse(bad)
        self.assertEqual(panel.Location.line(None), b"-location off\n")
        self.assertEqual(panel.Location.line({"latitude": 1.5, "longitude": -2, "accuracy": 10}),
                         b"-location 1.5000000 -2.0000000 10.0\n")

    def test_saved_without_guest(self):
        result = self.location.set({"latitude": 10, "longitude": 20})
        self.assertFalse(result["delivered"])
        self.assertEqual(json.loads((Path(self.dir.name) / "location").read_text())["latitude"], 10)

    def test_given_once_per_boot(self):
        fd = self.reader()
        try:
            self.ready.write_text("1")
            self.assertTrue(self.location.set({"latitude": 10, "longitude": 20, "accuracy": 5})["delivered"])
            self.assertEqual(os.read(fd, 100), b"-location 10.0000000 20.0000000 5.0\n")
            boot = self.location._boot()
            self.assertEqual(self.location.given, boot)
            # A new boot makes home-ready anew: the watcher gives the saved position again.
            self.ready.unlink()
            self.ready.write_text("2")
            os.utime(self.ready, ns=(1, 1))
            with patch.object(panel.time, "sleep", side_effect=StopIteration):
                with self.assertRaises(StopIteration):
                    self.location.watch()
            self.assertEqual(os.read(fd, 100), b"-location 10.0000000 20.0000000 5.0\n")
        finally:
            os.close(fd)

    def locationd(self, pid):
        """Make locationd's process pid (its comm), and only it."""
        for entry in self.proc.iterdir():
            (entry / "comm").unlink()
            entry.rmdir()
        (self.proc / str(pid)).mkdir()
        (self.proc / str(pid) / "comm").write_bytes(b"locationd\n")

    def test_given_again_to_a_new_locationd(self):
        fd = self.reader()
        try:
            (self.proc / "7").mkdir()
            (self.proc / "7" / "comm").write_bytes(b"SpringBoard\n")
            self.locationd(40)
            self.ready.write_text("1")
            self.assertTrue(self.location.set({"latitude": 10, "longitude": 20, "accuracy": 5})["delivered"])
            self.assertEqual(os.read(fd, 100), b"-location 10.0000000 20.0000000 5.0\n")
            self.assertEqual(self.location.given[2], 40)
            # The same locationd: nothing again.
            with patch.object(panel.time, "sleep", side_effect=StopIteration):
                with self.assertRaises(StopIteration):
                    self.location.watch()
            self.assertEqual(os.read(fd, 100), b"")
            # locationd restarted (a new pid): the watcher gives the saved position again.
            self.locationd(55)
            with patch.object(panel.time, "sleep", side_effect=StopIteration):
                with self.assertRaises(StopIteration):
                    self.location.watch()
            self.assertEqual(os.read(fd, 100), b"-location 10.0000000 20.0000000 5.0\n")
            self.assertEqual(self.location.given[2], 55)
        finally:
            os.close(fd)

    def test_enable_location_services(self):
        root = Path(self.dir.name) / "root"
        path = root / "private/var/mobile/Library/Preferences/com.apple.locationd.plist"
        self.assertTrue(panel.enable_location_services(root))
        self.assertTrue(plistlib.loads(path.read_bytes())["LocationServicesEnabledIn8.0"])
        path.write_bytes(plistlib.dumps({"LocationServicesEnabledIn8.0": False, "Other": 1}))
        self.assertFalse(panel.enable_location_services(root))
        self.assertFalse(plistlib.loads(path.read_bytes())["LocationServicesEnabledIn8.0"])


class TweakAppsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.data = Path(temp.name)
        self.root = self.data / "root"

    def app(self, path, info, strings=None):
        app = self.root / path
        app.mkdir(parents=True)
        (app / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        if strings:
            (app / "en.lproj").mkdir()
            (app / "en.lproj/InfoPlist.strings").write_bytes(plistlib.dumps(strings, fmt=plistlib.FMT_BINARY))

    def test_lists_and_saves(self):
        self.app("System/Library/CoreServices/SpringBoard.app",
                 dict(CFBundleIdentifier="com.apple.springboard", CFBundleExecutable="SpringBoard"))
        self.app("Applications/MobileSafari.app", dict(CFBundleIdentifier="com.apple.mobilesafari",
                 CFBundleExecutable="MobileSafari", CFBundleName="MobileSafari"), dict(CFBundleDisplayName="Safari"))
        self.app("Applications/Calculator.app", dict(CFBundleIdentifier="com.apple.calculator",
                 CFBundleExecutable="Calculator", CFBundleDisplayName="Calculator"))
        self.app("Applications/Setup.app", dict(CFBundleIdentifier="com.apple.purplebuddy",
                 CFBundleExecutable="Setup", SBAppTags=["hidden"]))
        self.app("Applications/NoExe.app", dict(CFBundleIdentifier="com.apple.noexe"))
        self.app("Applications/SequoiaTranslator.app", dict(CFBundleIdentifier="com.apple.Translate",
                 CFBundleExecutable="SequoiaTranslator", CFBundleName="SequoiaTranslator"))
        (self.root / "Applications/SequoiaTranslator.app/InfoPlist.loctable").write_bytes(plistlib.dumps(
            dict(en=dict(CFBundleDisplayName="Translate"), ja=dict(CFBundleDisplayName="翻訳")), fmt=plistlib.FMT_BINARY))
        self.app("Applications/ActivityMessagesApp.app", dict(CFBundleIdentifier="com.apple.ActivityMessagesApp",
                 CFBundleExecutable="ActivityMessagesApp", LSApplicationLaunchProhibited=True))
        self.app("Applications/PreviewShell.app", dict(CFBundleIdentifier="com.apple.PreviewShell",
                 CFBundleExecutable="PreviewShell", CFBundleName="Xcode Previews",
                 SBIconVisibilityDefaultVisible=False))
        self.app("private/var/containers/Bundle/Application/A/X.app",
                 dict(CFBundleIdentifier="com.example.x", CFBundleDisplayName="Example"))
        # The removable system apps, each in a bundle container: iOS's own, named as on the Home
        # Screen. One still in /Applications too (an interrupted move) is listed once.
        for name in ("AppleTV.app", "Calculator.app", "Hidden.app"):
            (self.root / "System/Library/AppPlaceholders" / name).mkdir(parents=True)
        self.app("private/var/containers/Bundle/Application/T/AppleTV.app",
                 dict(CFBundleIdentifier="com.apple.tv", CFBundleExecutable="AppleTV", CFBundleName="AppleTV"),
                 dict(CFBundleDisplayName="TV"))
        self.app("private/var/containers/Bundle/Application/C/Calculator.app",
                 dict(CFBundleIdentifier="com.apple.calculator", CFBundleExecutable="Calculator"))
        self.app("private/var/containers/Bundle/Application/H/Hidden.app",
                 dict(CFBundleIdentifier="com.apple.hidden", CFBundleExecutable="Hidden", SBAppTags=["hidden"]))
        # A jbroot beside the containers is not an app.
        (self.root / "private/var/containers/Bundle/Application/.jbroot-C3667980CD5566A2/Applications").mkdir(parents=True)

        listed = panel.tweak_apps(self.data)
        self.assertEqual([(a["bundle"], a["name"], a["kind"]) for a in listed["apps"]], [
            ("com.apple.springboard", "Home Screen", "system"),
            ("com.apple.calculator", "Calculator", "system"),
            ("com.apple.mobilesafari", "Safari", "system"),
            ("com.apple.Translate", "Translate", "system"),
            ("com.apple.tv", "TV", "system"),
            ("com.example.x", "Example", "installed"),
        ])
        self.assertEqual(listed["picked"], [])
        self.assertFalse(any(a["picked"] for a in listed["apps"]))

        self.assertEqual(panel.set_tweak_apps(["com.example.x", "com.apple.springboard", "com.example.x"], self.data),
                         ["com.apple.springboard", "com.example.x"])
        self.assertEqual((self.root / "private/var/idroid/tweak-apps.txt").read_text(),
                         "com.apple.springboard\ncom.example.x\n")
        listed = panel.tweak_apps(self.data)
        self.assertEqual([a["bundle"] for a in listed["apps"] if a["picked"]], ["com.apple.springboard", "com.example.x"])
        self.assertEqual(panel.set_tweak_apps([], self.data), [])

    def test_rejects_bad_lists(self):
        for bad in (None, "com.example.x", ["a b"], ["a\nb"], [3], ["x" * 201], ["ok"] * 1001):
            with self.assertRaises(ValueError):
                panel.set_tweak_apps(bad, self.data)
        self.assertFalse((self.root / "private/var/idroid/tweak-apps.txt").exists())

    def test_packages_state(self):
        (self.data / "packages.json").write_text(json.dumps(dict(
            sileo=False, tweaks=False, roothide=True, error=None, installed=True, scheme="roothide")))
        state = panel.packages_state(self.data)
        self.assertEqual((state["roothide"], state["installed"], state["scheme"]), (True, True, "roothide"))
        (self.data / "packages.json").write_text(json.dumps(dict(installed=True, scheme="other")))
        self.assertIsNone(panel.packages_state(self.data)["scheme"])
        (self.data / "packages.json").write_text("{}")
        state = panel.packages_state(self.data)
        self.assertEqual((state["roothide"], state["installed"], state["scheme"]), (False, False, None))


if __name__ == "__main__":
    unittest.main()
