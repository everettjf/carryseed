# SPDX-License-Identifier: GPL-3.0-or-later
"""Resource lifecycle, interrupted processes and fail-closed recovery; no VM needed."""
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest

from resources import Task, inventory


class Resources(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.task = Task(self.root / "run", purpose="test fixture")
        self.addCleanup(lambda: self.task.close("finished") if self.task.lease else None)

    def file(self, name="data.img", keep=False):
        with self.task.creating(name, keep=keep) as path:
            path.write_bytes(b"test disk")
        return path

    def test_review_then_cleanup_retains_evidence_and_snapshot(self):
        disk = self.file()
        source = self.root / "source.img"
        source.write_bytes(b"original")
        report = self.task.folder / "results.json"
        report.write_text('"pass"')
        movie = self.task.folder / "final.mp4"
        movie.write_bytes(b"final")
        with self.task.creating("prepared", kind="directory", keep=True) as snapshot:
            snapshot.mkdir()
            (snapshot / "data.img").write_bytes(b"keep")
        result = self.task.cleanup()
        self.assertFalse(result["applied"])
        self.assertTrue(disk.exists())
        self.assertEqual(result["resources"][0]["logical_bytes"], 9)
        result = self.task.cleanup(True)
        self.assertTrue(result["applied"])
        self.assertFalse(disk.exists())
        self.assertEqual((snapshot / "data.img").read_bytes(), b"keep")
        self.assertEqual(source.read_bytes(), b"original")
        self.assertTrue(report.exists() and movie.exists())
        self.assertIn("observed_free_bytes_delta", result)
        self.assertIn("shared APFS", result["space_note"])
        self.assertEqual(self.task.cleanup(True)["removed"], [])

    def test_active_task_and_live_process_are_blocked(self):
        disk = self.file()
        self.assertTrue(Task(self.task.folder).cleanup(True)["blocked"])
        self.task.launched(os.getpid())
        self.assertTrue(self.task.cleanup(True)["blocked"])
        self.assertTrue(disk.exists())
        self.task.stopped()
        self.assertFalse(self.task.cleanup(True)["blocked"])

    def test_locked_disk_and_vm_lock_protect_entire_run(self):
        disk = self.file()
        second = self.file("rootfs.img")
        for path in (disk, self.task.folder / "vm.lock"):
            path.touch(exist_ok=True)
            with path.open("rb") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                self.assertTrue(self.task.cleanup(True)["blocked"])
                self.assertTrue(disk.exists() and second.exists())
        self.assertTrue(self.task.cleanup(True)["applied"])

    def test_replaced_file_symlink_and_hard_link_refused(self):
        disk = self.file()
        other = self.root / "other"
        other.write_bytes(b"important")
        original = disk.with_suffix(".old")
        disk.rename(original)
        disk.write_bytes(b"replacement")
        self.assertTrue(self.task.cleanup(True)["blocked"])
        disk.unlink()
        disk.symlink_to(other)
        self.assertTrue(self.task.cleanup(True)["blocked"])
        self.assertEqual(other.read_bytes(), b"important")
        disk.unlink()
        original.rename(disk)
        os.link(disk, self.root / "hardlink")
        self.assertTrue(self.task.cleanup(True)["blocked"])

    def test_pending_launch_and_unsealed_resource_refused(self):
        disk = self.file()
        self.task.launching()
        self.assertTrue(self.task.cleanup(True)["blocked"])
        self.task.stopped()
        self.task.register("partial.img")
        (self.task.folder / "partial.img").write_bytes(b"partial")
        self.assertTrue(self.task.cleanup(True)["blocked"])
        self.assertTrue(disk.exists())

    def test_external_runtime_owned_and_not_followed(self):
        runtime = self.task.runtime()
        self.addCleanup(lambda: __import__('shutil').rmtree(runtime) if runtime.exists() else None)
        other = self.root / "user-data"
        other.mkdir()
        (other / "final.mp4").write_bytes(b"keep")
        (runtime / "link").symlink_to(other, target_is_directory=True)
        self.assertTrue(self.task.cleanup(True)["applied"])
        self.assertFalse(runtime.exists())
        self.assertTrue((other / "final.mp4").exists())

    def test_runtime_marker_replacement_refused(self):
        runtime = self.task.runtime()
        self.addCleanup(lambda: __import__('shutil').rmtree(runtime) if runtime.exists() else None)
        (runtime / ".owner").write_text("another task")
        self.assertTrue(self.task.cleanup(True)["blocked"])

    def test_unmanaged_and_retained_inventory(self):
        self.file()
        (self.root / "data.img").write_bytes(b"unmanaged")
        self.task.close("finished")
        result = inventory(self.root)
        self.assertEqual(len(result["runs"]), 1)
        self.assertEqual([r["state"] for r in result["unmanaged"]], ["unmanaged"])
        self.assertTrue((self.root / "data.img").exists())

    def test_manifest_paths_and_directory_identity_refused(self):
        for name in ("../source.img", str(self.root / "source.img"), "resources.json"):
            with self.assertRaises(ValueError):
                self.task.register(name)
        with self.task.creating("prepared", kind="directory", keep=True) as path:
            path.mkdir()
        with self.assertRaises(ValueError):
            self.task.register("prepared/data.img")
        self.task.close("finished")
        manifest = self.task.folder / "resources.json"
        data = json.loads(manifest.read_text())
        data["identity"] = [0, 0]
        manifest.write_text(json.dumps(data))
        with self.assertRaises(ValueError):
            Task(self.task.folder)

    def child(self, mode):
        path = self.root / mode
        code = '''
import os, signal, sys, time
from pathlib import Path
from resources import Task
from lab import install_cancellation
install_cancellation()
p=Path(sys.argv[1]); mode=sys.argv[2]
task=Task(p, purpose='interruption fixture')
try:
    with task.creating('data.img') as disk: disk.write_bytes(b'disk')
    (p/'results.json').write_text('evidence')
    print('READY', flush=True)
    if mode=='failed': raise RuntimeError('injected failure')
    if mode=='finished': pass
    else: time.sleep(60)
finally:
    task.cleanup(True)
    task.close(mode)
'''
        child = subprocess.Popen([sys.executable, "-c", code, str(path), mode],
                                 env=dict(os.environ, PYTHONPATH=str(Path(__file__).parent.resolve())),
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: child.kill() if child.poll() is None else None)
        self.assertEqual(child.stdout.readline().strip(), "READY")
        return child, path

    def test_normal_failure_and_sigint_release_temporary_disk(self):
        for mode in ("finished", "failed", "interrupt", "terminate"):
            with self.subTest(mode=mode):
                child, path = self.child(mode)
                if mode in ("interrupt", "terminate"):
                    child.send_signal(signal.SIGINT if mode == "interrupt" else signal.SIGTERM)
                child.communicate(timeout=10)
                self.assertEqual(child.returncode == 0, mode == "finished")
                self.assertFalse((path / "data.img").exists())
                self.assertTrue((path / "results.json").exists())
                self.assertTrue(json.loads((path / "cleanup.json").read_text())["applied"])

    def test_sigkill_recovery_requires_explicit_apply(self):
        child, path = self.child("killed")
        child.kill()
        child.communicate(timeout=10)
        task = Task(path)
        self.assertFalse(task.cleanup()["applied"])
        self.assertTrue((path / "data.img").exists())
        self.assertTrue(task.cleanup(True)["applied"])
        self.assertTrue((path / "results.json").exists())
        self.assertEqual(json.loads((path / "resources.json").read_text())["state"], "recovered")


if __name__ == "__main__":
    unittest.main()
