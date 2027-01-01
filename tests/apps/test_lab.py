# SPDX-License-Identifier: GPL-3.0-or-later
"""No SDK, Docker, device data or network needed."""
from contextlib import redirect_stdout
from io import StringIO
import json
import sys
import threading
import time
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import batch
import compare
import fixtures
import lab
import report

SAMPLE = dict(bundle="org.carryseed.fixture.000", version="1.0", build="1", scenario="storage-v1")


class Fake:
    def __init__(self, folder):
        self.folder = folder
        self.rebooted = False
        self.taps = 0
        self.restore = "12345678"
        self.front = SAMPLE["bundle"]

    def call(self, op, *args, **kwargs):
        if op == "apps":
            return {"apps": [dict(SAMPLE, kind="installed")]}
        if op == "screen":
            text = "Restored" if self.rebooted else "Saved" if self.taps == 2 else "Ready"
            return dict(frame=self.taps, app=self.front, texts=[dict(text=text)])
        if op == "tap":
            self.taps += 1
            if self.taps == 1:
                raise RuntimeError("screen changed, nothing was done")
        if op == "stacks":
            return dict(processes=[])
        if op == "log":
            return dict(lines=["LabRestored " + self.restore if self.rebooted else "LabSaved 12345678"])
        if op == "crash":
            return dict(reports=[dict(file="old")])
        if op == "kill":
            return dict(result="ended 0")
        if op not in ("key", "open", "tap"):
            raise AssertionError(op)
        return {}

    def sample_memory(self):
        pass

    def reboot(self):
        self.rebooted = True


class Lab(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.dev = Fake(self.folder)

    def execute(self, rows, mode="installed"):
        with redirect_stdout(StringIO()):
            result = batch.run(self.dev, rows, self.folder, mode)
        self.assertTrue(result["complete"])
        self.assertEqual(result["new_crashes"], [])
        return result["cases"]

    def test_roundtrip(self):
        case, = self.execute([SAMPLE])
        self.assertEqual(case["task"]["stale_frames"], 1)
        self.assertEqual(case["reopen"]["status"], "pass")
        self.assertNotIn("12345678", json.dumps(case))
        self.assertTrue(self.dev.rebooted)

    def test_wrong_value_and_retry(self):
        self.dev.restore = "12345679"
        case, = self.execute([SAMPLE])
        self.assertEqual(case["reopen"]["reason"], "wrong_token")
        path = self.folder / "manifest.json"
        lab.save(path, [SAMPLE])
        self.assertEqual(batch.select(path, [self.folder / "results.json"]), [SAMPLE])
        lab.save(path, [dict(SAMPLE, build="2")])
        with self.assertRaises(ValueError):
            batch.select(path, [self.folder / "results.json"])

    def test_coverage(self):
        rows = [dict(SAMPLE, build="2"), dict(SAMPLE, bundle="missing")]
        cases = self.execute(rows)
        self.assertEqual([c["install"]["reason"] for c in cases], ["version_mismatch", "absent"])
        self.assertFalse(self.dev.rebooted)
        self.assertEqual(batch.summarize(cases, 1)["counts"]["cold"], {"not_run": 2})
        cases = self.execute([SAMPLE, rows[1]], "install")
        self.assertEqual([c["install"]["reason"] for c in cases], ["already_installed", "missing_ipa"])

    def test_foreground(self):
        self.dev.front = "another"
        with patch.object(batch.time, "sleep"), patch.object(batch.time, "monotonic", side_effect=[0, 1, 30]):
            with self.assertRaisesRegex(batch.Failure, "not_foreground"):
                batch.screen(self.dev, SAMPLE, "Ready")

    def test_fixed_catalog(self):
        rows = [dict(bundleId=f"test.{i}", n=i, version="1", build="1") for i in reversed(range(101))]
        path = self.folder / "apps.json"
        lab.save(path, rows)
        catalog = fixtures.catalog(path)
        self.assertEqual(len(catalog), 100)
        self.assertEqual(catalog[0]["bundle"], "test.0")
        self.assertEqual(catalog[-1]["bundle"], "test.99")
        lab.save(path, [rows[1]] * 100)
        with self.assertRaises(ValueError):
            fixtures.catalog(path)

    def test_compare(self):
        folders = [self.folder / str(i) for i in range(4)]
        for i, folder in enumerate(folders):
            folder.mkdir()
            engine = str(i // 2)
            lab.save(folder / "run.json", dict(id=i, environment={"os": "test"}, boots=[engine],
                                              kernel=dict(sha256=engine)))
            lab.save(folder / "abi.json", dict(probe=dict(binary="same", records=engine,
                                                         status="pass" if i < 2 else "fail")))
        self.assertEqual(compare.compare(folders)["counts"], {"regression": 1})
        self.assertEqual(compare.compare(folders[::-1])["counts"], {"fixed": 1})
        with self.assertRaises(ValueError):
            compare.compare(folders[:2] * 2)
        path = folders[-1] / "run.json"
        meta = json.loads(path.read_text())
        lab.save(path, dict(meta, boots=[]))
        with self.assertRaises(ValueError):
            compare.compare(folders)
        lab.save(path, dict(meta, environment={"os": "different"}))
        with self.assertRaises(ValueError):
            compare.compare(folders)

    def test_classification(self):
        p, f, b = ("pass", ""), ("fail", "timeout"), ("blocked", "account")
        self.assertEqual(compare.classify(p, f, f, f), "unstable")
        self.assertEqual(compare.classify(p, p, b, b), "inconclusive")
        self.assertEqual(compare.classify(f, f, f, f), "both_fail")
        self.assertEqual(compare.classify(p, p, f, ("fail", "crash")), "unstable")

    def test_worker_reports(self):
        folders = []
        for i in range(4):
            folder = self.folder / str(i)
            folders.append(folder)
            for n in range(2):
                worker = folder / f"worker-{n}"
                worker.mkdir(parents=True)
                engine = str(i // 2)
                lab.save(worker / "run.json", dict(id=f"{i}-{n}", environment={"os": "same"},
                                                   boots=[engine, engine], kernel=dict(sha256=engine)))
                sample = dict(SAMPLE, bundle=f"sample.{n}")
                case = {p: dict(status="pass") for p in batch.PHASES}
                if i < 2 and n == 1:
                    case["reopen"] = dict(status="fail", reason="wrong_token")
                lab.save(worker / "results.json", dict(complete=True, mode="install", cases=[dict(case, sample=sample)]))
        self.assertEqual(compare.compare(folders)["counts"], {"unchanged": 7, "fixed": 1})
        rows = [dict(SAMPLE, bundle=f"sample.{n}") for n in range(2)]
        with self.assertRaises(ValueError):
            report.aggregate(rows, [folders[0], folders[2]])
        for folder in folders[2:]:
            for file in folder.glob("worker-*/run.json"):
                meta = json.loads(file.read_text())
                lab.save(file, dict(meta, kernel=dict(sha256="0"), boots=["0", "0"]))
        self.assertEqual(compare.compare(folders)["counts"], {"unchanged": 7, "unstable": 1})
        result = report.aggregate(rows, [folders[0], folders[2]])
        self.assertEqual((result["first_pass"], result["latest_pass"]), (1, 2))
        self.assertEqual(result["changed"], ["sample.1"])
        with self.assertRaises(ValueError):
            report.aggregate(rows, [folders[0], folders[0]])

    def test_cancel_inflight_control_command_and_allow_stop(self):
        app = self.folder / "Contents"
        (app / "MacOS").mkdir(parents=True)
        command = app / "MacOS/carryseed"
        ready = self.folder / "ready"
        command.write_text("#!/usr/bin/env python3\n# SPDX-License-Identifier: GPL-3.0-or-later\n"
                           "import json, pathlib, sys, time\n"
                           f"pathlib.Path({str(ready)!r}).touch()\n"
                           "if sys.argv[1] != 'stop': time.sleep(60)\n"
                           "print(json.dumps({'ok': True}))\n")
        command.chmod(0o755)
        device = lab.Device(self.folder, str(self.folder / "cli.sock"))
        failures = []
        def call():
            try:
                device.call("screen")
            except InterruptedError:
                failures.append("cancelled")
        original_popen = lab.sp.Popen
        def interpreter(arguments, **kwargs):
            # Execute our Python stand-in through the interpreter, including on noexec /tmp.
            return original_popen([sys.executable, *arguments], **kwargs)
        with patch.object(lab, "APP", app), patch.object(lab.sp, "Popen", side_effect=interpreter):
            worker = threading.Thread(target=call)
            worker.start()
            try:
                deadline = time.monotonic() + 5
                while not ready.exists() and time.monotonic() < deadline:
                    time.sleep(.02)
                self.assertTrue(ready.exists())
                lab.CANCELLED.set()
                worker.join(3)
                self.assertFalse(worker.is_alive())
                self.assertEqual(failures, ["cancelled"])
                self.assertTrue(device.call("stop")["ok"])
            finally:
                lab.CANCELLED.clear()
                worker.join(5)

    def test_locks(self):
        disk = self.folder / "data.img"
        disk.touch()
        with lab.locked(disk):
            with self.assertRaises(BlockingIOError):
                lab.locked(disk)
        with lab.locked(disk):
            pass


if __name__ == "__main__":
    unittest.main()
