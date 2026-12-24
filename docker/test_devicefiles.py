# SPDX-License-Identifier: GPL-3.0-or-later
import io
import os
import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import devicefiles as files


class FilesTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.mobile = self.root / "private/var/mobile"
        self.files = self.container("Shared/AppGroup", files.LOCAL_STORAGE) / "File Provider Storage"
        self.documents = self.container("Data/Application", "com.a.b") / "Documents"
        self.dcim = self.mobile / "Media/DCIM"
        for folder in (self.files, self.documents, self.dcim, self.root / "Applications/Files.app",
                       self.root / "Applications/MobileSlideShow.app"):
            folder.mkdir(parents=True)
        for name in ("chown", "fchown"):  # (only root gives files away)
            patcher = patch.object(files.os, name, lambda *a, **k: None)
            patcher.start()
            self.addCleanup(patcher.stop)

    def container(self, kind, identifier):
        made = self.mobile / "Containers" / kind / identifier.replace(".", "-")
        made.mkdir(parents=True)
        (made / files.METADATA).write_bytes(plistlib.dumps({"MCMMetadataIdentifier": identifier}))
        return made

    def put(self, path, content=b"hello", place="files", **more):
        return files.put(self.root, place, path, io.BytesIO(content), len(content), **more)

    def test_places(self):
        apps = [{"bundle": "com.a.b", "name": "Notes"}, {"bundle": "com.none", "name": "None"}]
        self.assertEqual([(p["place"], p["name"]) for p in files.places(self.root, apps)],
                         [("files", "Files"), ("photos", "Photos"), ("app:com.a.b", "Notes")])
        (self.root / "Applications/Files.app").rmdir()  # a watch
        (self.root / "Applications/MobileSlideShow.app").rmdir()
        self.assertEqual([p["place"] for p in files.places(self.root, apps)], ["app:com.a.b"])

    def test_put_list_get(self):
        self.assertEqual(self.put("Reports/May +1.txt"), "May +1.txt")
        self.assertEqual(self.put("Reports/May +1.txt", b"second"), "May +1 2.txt")
        self.assertEqual(self.put("Reports/May +1.txt", b"new", replace=True), "May +1.txt")
        (self.files / ".hidden").write_text("x")
        self.assertEqual([e["name"] for e in files.listing(self.root, "files")], ["Reports"])
        self.assertEqual([(e["name"], e["kind"], e["size"]) for e in files.listing(self.root, "files", "Reports")],
                         [("May +1 2.txt", "file", 6), ("May +1.txt", "file", 3)])
        source, size = files.open_file(self.root, "files", "Reports/May +1.txt")
        with source:
            self.assertEqual((source.read(), size), (b"new", 3))
        self.assertEqual(sorted(os.listdir(self.files / "Reports")), ["May +1 2.txt", "May +1.txt"])

    def test_an_upload_cut_short_leaves_nothing(self):
        with self.assertRaisesRegex(ValueError, "incomplete"):
            files.put(self.root, "files", "a.bin", io.BytesIO(b"abc"), 10)
        self.assertEqual(os.listdir(self.files), [])

    def test_stays_in_its_place(self):
        outside = self.root / "secret"
        outside.mkdir()
        (outside / "key").write_text("k")
        (self.documents / "out").symlink_to(outside)
        (self.documents / "key").symlink_to(outside / "key")
        self.assertEqual(files.listing(self.root, "app:com.a.b"), [])
        for path in ("out/key", "key", "../../x", "out/../key"):
            with self.assertRaises((OSError, ValueError)):
                files.open_file(self.root, "app:com.a.b", path)
        for path in ("out/new", "../new", ""):
            with self.assertRaises((OSError, ValueError)):
                self.put(path, place="app:com.a.b")
        with self.assertRaises((OSError, ValueError)):
            files.remove(self.root, "app:com.a.b", "out/key")
        self.assertEqual(os.listdir(outside), ["key"])
        files.remove(self.root, "app:com.a.b", "out")  # the link itself
        self.assertEqual(os.listdir(outside), ["key"])
        for place in ("app:../x", "app:com.none", "", None, "root"):
            with self.assertRaises(files.NoPlace):
                files.listing(self.root, place)

    def test_folders_and_delete(self):
        files.make_folder(self.root, "files", "A/B")
        files.make_folder(self.root, "files", "A/B")
        self.put("A/B/c.txt")
        files.remove(self.root, "files", "A")
        self.assertEqual(files.listing(self.root, "files"), [])
        with self.assertRaises(ValueError):
            files.remove(self.root, "files", "")
        with self.assertRaises(FileNotFoundError):
            files.remove(self.root, "files", "none")

    def test_photos(self):
        seen = []

        def ask(token):
            folder = self.root / "private/var/idroid/photos" / token
            seen.append({p.name: p.read_bytes() for p in folder.iterdir()})
            return "ok"

        self.assertEqual(self.put("Cat.HEIC", b"cat", place="photos", ask=ask), "Cat.HEIC")
        self.assertEqual(seen, [{"Cat.HEIC": b"cat"}])
        self.assertEqual(os.listdir(self.root / "private/var/idroid/photos"), [])
        with self.assertRaisesRegex(ValueError, "pictures and videos"):
            self.put("a.txt", place="photos", ask=ask)
        with self.assertRaisesRegex(ValueError, "Photos did not take"):
            self.put("a.png", place="photos", ask=lambda token: "Photos did not take a.png")
        with self.assertRaises(ValueError):
            files.remove(self.root, "photos", "100APPLE/IMG_0001.HEIC")

    def test_no_space(self):
        with patch.object(files, "KEEP_FREE", 1 << 62), self.assertRaisesRegex(ValueError, "space"):
            self.put("a.txt")


if __name__ == "__main__":
    unittest.main()
