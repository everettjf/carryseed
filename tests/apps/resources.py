#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Owned lab resources: inspect by default, recover stopped runs with --apply."""
import argparse
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import shutil
import stat
import time
import uuid

RUNTIME_ROOT = Path("/tmp").resolve()
MANIFEST = "resources.json"
LEASE = ".resources.lock"


def save(path, value):
    temporary = path.with_name(path.name + ".tmp")
    with temporary.open("w") as file:
        json.dump(value, file, indent=2)
        file.write("\n")
        file.flush()
        os.fsync(file.fileno())
    temporary.replace(path)


def identity(path):
    s = path.lstat()
    return [s.st_dev, s.st_ino]


def no_links(path):
    return not any(p.is_symlink() for p in (path, *path.parents))


def alive(pid):
    if not isinstance(pid, int) or pid <= 0:
        raise ValueError("invalid process identifier")
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def usage(path):
    logical = allocated = 0
    if path.exists() or path.is_symlink():
        items = [path]
        if path.is_dir() and not path.is_symlink():
            items.extend(p for base, dirs, files in os.walk(path, followlinks=False)
                         for p in (Path(base) / n for n in files))
        for item in items:
            s = item.lstat()
            logical += s.st_size
            allocated += s.st_blocks * 512
    return dict(logical_bytes=logical, allocated_bytes=allocated)


class Task:
    """One exclusive output directory; reports and unregistered files are retained."""
    def __init__(self, folder, purpose=None):
        folder = Path(os.path.abspath(folder))
        if not no_links(folder):
            raise ValueError("symlink in task path")
        if purpose is not None:
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        self.folder = folder
        self.lease = None
        if purpose is not None:
            self.data = dict(schema=1, id=uuid.uuid4().hex, folder=str(folder),
                             identity=identity(folder), purpose=purpose, state="active",
                             owner_pid=os.getpid(), created=time.time(), launch="stopped",
                             processes=[], resources=[])
            self.lease = (folder / LEASE).open("xb")
            fcntl.flock(self.lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.write()
        else:
            path = folder / MANIFEST
            if path.is_symlink() or not stat.S_ISREG(path.lstat().st_mode) or path.stat().st_size > 1024 * 1024:
                raise ValueError("invalid resource manifest")
            self.data = json.loads(path.read_text())
            d = self.data
            if (d.get("schema") != 1 or d.get("folder") != str(folder) or
                    d.get("identity") != identity(folder) or
                    not isinstance(d.get("id"), str) or
                    len(d["id"]) != 32 or any(c not in "0123456789abcdef" for c in d["id"])):
                raise ValueError("resource manifest does not match its output directory")
            if len(d.get("resources", [])) > 100 or len(d.get("processes", [])) > 1000:
                raise ValueError("resource manifest exceeds limits")
            paths = [r["path"] for r in d["resources"]]
            if len(paths) != len(set(paths)):
                raise ValueError("duplicate resource")
            for resource in d["resources"]:
                self.path(resource)
                if resource["kind"] not in ("file", "directory") or resource["retention"] not in ("keep", "temporary"):
                    raise ValueError("invalid resource policy")
            resolved = [self.path(r) for r in d["resources"]]
            if any(a != b and (a.is_relative_to(b) or b.is_relative_to(a)) for a in resolved for b in resolved):
                raise ValueError("overlapping resources")

    def write(self):
        save(self.folder / MANIFEST, self.data)

    def path(self, resource):
        name = resource["path"]
        if resource.get("external"):
            expected = RUNTIME_ROOT / ("carryseed-lab-" + self.data["id"])
            if name != str(expected) or resource["kind"] != "directory":
                raise ValueError("unrecognized external resource")
            return expected
        relative = Path(name)
        if (relative.is_absolute() or not relative.parts or ".." in relative.parts or
                relative.parts[0] in (MANIFEST, LEASE, "cleanup.json")):
            raise ValueError("resource escapes task directory")
        return self.folder / relative

    def register(self, name, kind="file", keep=False, external=False):
        if self.lease is None:
            raise ValueError("only the active task owner can register resources")
        row = dict(path=str(name), kind=kind, retention="keep" if keep else "temporary",
                   external=external, identity=None)
        path = self.path(row)
        if path.exists() or path.is_symlink():
            raise ValueError("resource already exists: " + str(path))
        if any(path == self.path(r) or path.is_relative_to(self.path(r)) or self.path(r).is_relative_to(path)
               for r in self.data["resources"]):
            raise ValueError("resource already registered or overlaps another resource")
        self.data["resources"].append(row)
        self.write()
        return row

    def seal(self, row):
        path = self.path(row)
        if path.exists() and no_links(path):
            row["identity"] = identity(path)
        self.write()

    @contextmanager
    def creating(self, name, kind="file", keep=False):
        row = self.register(name, kind, keep)
        try:
            yield self.path(row)
        finally:
            self.seal(row)

    def runtime(self):
        path = RUNTIME_ROOT / ("carryseed-lab-" + self.data["id"])
        row = self.register(path, "directory", external=True)
        path.mkdir(mode=0o700)
        (path / ".owner").write_text(self.data["id"])
        self.seal(row)
        return path

    def launching(self):
        self.data["launch"] = "pending"
        self.write()

    def launched(self, pid):
        self.data["processes"].append(pid)
        self.data["launch"] = "running"
        self.write()

    def stopped(self):
        # Called only after wait() reaped the owned panel. Disk locks are checked separately.
        self.data["processes"] = []
        self.data["launch"] = "stopped"
        self.write()

    def close(self, state):
        self.data["state"] = state
        self.write()
        if self.lease:
            self.lease.close()
            self.lease = None

    @contextmanager
    def exclusive(self):
        if self.lease:
            yield
            return
        path = self.folder / LEASE
        if not no_links(path) or not stat.S_ISREG(path.lstat().st_mode):
            raise ValueError("invalid task lock")
        with path.open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            # Reload under lock, so a stale inspection cannot authorize a changed manifest.
            self.data = Task(self.folder).data
            yield

    def inspect(self):
        rows = []
        for resource in self.data["resources"]:
            path = self.path(resource)
            state = "missing"
            if path.exists() or path.is_symlink():
                state = "temporary" if resource["retention"] == "temporary" else "retained"
                if (not no_links(path) or identity(path) != resource["identity"] or
                        (resource["kind"] == "file" and
                         (not stat.S_ISREG(path.lstat().st_mode) or path.lstat().st_nlink != 1)) or
                        (resource["kind"] == "directory" and not path.is_dir())):
                    state = "unverified"
                if resource.get("external") and state != "unverified":
                    owner = path / ".owner"
                    if not no_links(owner) or not owner.is_file() or owner.read_text() != self.data["id"]:
                        state = "unverified"
            rows.append(dict(path=str(path), kind=resource["kind"], state=state, **usage(path)))
        live = [pid for pid in self.data["processes"] if alive(pid)]
        return dict(id=self.data["id"], output=str(self.folder), purpose=self.data["purpose"],
                    state=self.data["state"], launch=self.data["launch"], live_processes=live,
                    activity="running" if live else "unresolved" if self.data["launch"] == "pending" else "stopped",
                    resources=rows, retained_output=True)

    def cleanup(self, apply=False):
        try:
            with self.exclusive():
                result = self.inspect()
                blocked = []
                if result["live_processes"] or result["launch"] == "pending":
                    blocked.append("live process or incomplete launch; inspect the worker first")
                if any(r["state"] == "unverified" for r in result["resources"]):
                    blocked.append("resource identity could not be verified")
                # Hold all relevant locks until removal, including the launcher's device lock.
                locks = []
                try:
                    for path in [self.folder / "vm.lock", *[Path(r["path"]) for r in result["resources"]
                                 if r["state"] == "temporary" and r["kind"] == "file"]]:
                        if path.exists():
                            if not no_links(path) or not stat.S_ISREG(path.lstat().st_mode):
                                blocked.append("invalid lock path")
                                continue
                            lock = path.open("rb")
                            locks.append(lock)
                            try:
                                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                            except BlockingIOError:
                                blocked.append("resource is locked: " + str(path))
                    result.update(blocked=blocked, applied=False, removed=[])
                    if apply and not blocked:
                        before = shutil.disk_usage(self.folder).free
                        for row in result["resources"]:
                            if row["state"] != "temporary":
                                continue
                            path = Path(row["path"])
                            # Recheck before mutation, without following substituted links.
                            resource = next(r for r in self.data["resources"] if self.path(r) == path)
                            if not no_links(path) or identity(path) != resource["identity"]:
                                raise ValueError("resource changed during cleanup")
                            if row["kind"] == "directory":
                                shutil.rmtree(path)
                            else:
                                path.unlink()
                            result["removed"].append(str(path))
                        result.update(applied=True, free_bytes_before=before,
                                      free_bytes_after=shutil.disk_usage(self.folder).free)
                        result["observed_free_bytes_delta"] = result["free_bytes_after"] - before
                        result["space_note"] = "Allocated blocks may be shared APFS clones; free-space delta includes concurrent system activity."
                        if not self.lease and self.data["state"] == "active":
                            self.data["state"] = "recovered"
                        result["state_after"] = self.data["state"]
                        self.data["cleaned"] = time.time()
                        self.write()
                    if apply:
                        save(self.folder / "cleanup.json", result)
                    return result
                finally:
                    for lock in locks:
                        lock.close()
        except BlockingIOError:
            return dict(output=str(self.folder), activity="active", blocked=["task is active or being cleaned"],
                        applied=False, removed=[])


def inventory(root):
    root = Path(root).absolute()
    manifests, disks = [], []
    for base, dirs, files in os.walk(root, followlinks=False):
        dirs[:] = [d for d in dirs if d not in (".git", "node_modules") and not (Path(base) / d).is_symlink()]
        if MANIFEST in files:
            manifests.append(Path(base))
        disks.extend(Path(base) / n for n in files if n in ("data.img", "rootfs.img"))
    runs, owned = [], []
    for folder in manifests:
        try:
            task = Task(folder)
            result = task.cleanup()
            if "resources" not in result:
                result.update(task.inspect())
            runs.append(result)
            owned.extend(task.path(r) for r in task.data["resources"])
        except (OSError, ValueError, KeyError, TypeError) as error:
            runs.append(dict(output=str(folder), blocked=[str(error)], applied=False))
    unmanaged = [dict(path=str(p), state="unmanaged", **usage(p)) for p in disks
                 if not any(p == r or p.is_relative_to(r) for r in owned)]
    return dict(runs=runs, unmanaged=unmanaged)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    scan = commands.add_parser("list", help="discover registered runs; unregistered disks are never removed")
    scan.add_argument("root", type=Path)
    clean = commands.add_parser("cleanup", help="inspect one run; --apply removes verified stopped temporary resources")
    clean.add_argument("output", type=Path)
    clean.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    try:
        result = inventory(args.root) if args.command == "list" else Task(args.output).cleanup(args.apply)
        print(json.dumps(result, indent=2))
        raise SystemExit(1 if result.get("blocked") else 0)
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(1, str(error) + "\n")
