# SPDX-License-Identifier: GPL-3.0-or-later
"""The files of a device's user, for the Mac to put in and take out: what the Files app keeps on
the device ("On My iPhone"), each installed app's Documents, and the pictures of Photos.

A place is one such folder; a path in it is relative, and no component of it is followed as a link:
what an app writes into its Documents cannot lead out of them.
"""
import errno
import os
import plistlib
import re
import secrets
import shutil
import stat
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path

MOBILE = 501
KEEP_FREE = 512 * 1024 * 1024  # iOS wants some room of its own
LOCAL_STORAGE = "group.com.apple.FileProvider.LocalStorage"
METADATA = ".com.apple.mobile_container_manager.metadata.plist"
PICTURES = frozenset("jpg jpeg png heic heif gif tif tiff webp dng bmp avif".split())
MOVIES = frozenset("mov mp4 m4v".split())


class NoPlace(ValueError):
    """The device has no such place."""


def _container(folder, identifier):
    """The container of `identifier` among those of a containers' folder, or None."""
    try:
        entries = sorted(os.scandir(folder), key=lambda e: e.name)
    except OSError:
        return None
    for entry in entries:
        if not entry.is_dir(follow_symlinks=False):
            continue
        try:
            with open(os.path.join(entry.path, METADATA), "rb") as f:
                if plistlib.load(f).get("MCMMetadataIdentifier") == identifier:
                    return Path(entry.path)
        except (OSError, ValueError, plistlib.InvalidFileException, AttributeError):
            continue
    return None


def has_app(root, *names):
    """Whether the system comes with an app of one of these names (one the user can delete is in
    AppPlaceholders, and installed from there)."""
    return any((root / folder / name).is_dir() for name in names
               for folder in ("Applications", "System/Applications", "System/Library/AppPlaceholders"))


def places(root, apps):
    """The places of the device: [{"place", "name", "writable"}]. apps: the installed ones
    ({"bundle", "name"})."""
    root = Path(root)
    found = []
    if folder(root, "files", missing_ok=True):
        found.append({"place": "files", "name": "Files", "writable": True})
    if (root / "private/var/mobile/Media/DCIM").is_dir() and has_app(root, "Photos.app", "MobileSlideShow.app"):
        found.append({"place": "photos", "name": "Photos", "writable": True})
    for app in apps:
        if folder(root, "app:" + app["bundle"], missing_ok=True):
            found.append({"place": "app:" + app["bundle"], "name": app["name"], "writable": True})
    return found


def folder(root, place, missing_ok=False):
    """The folder a place is, in this VM."""
    mobile = Path(root) / "private/var/mobile"
    found = None
    if place == "files":
        group = _container(mobile / "Containers/Shared/AppGroup", LOCAL_STORAGE)
        # (Its app is not on every system: a watch has the container and nothing that shows it.)
        if group and has_app(Path(root), "Files.app"):
            found = group / "File Provider Storage"
    elif place == "photos":
        found = mobile / "Media/DCIM"
    elif isinstance(place, str) and re.fullmatch(r"app:[A-Za-z0-9._-]{1,200}", place):
        data = _container(mobile / "Containers/Data/Application", place[4:])
        found = data / "Documents" if data else None
    if found and found.is_dir() and not found.is_symlink():
        return found
    if missing_ok:
        return None
    raise NoPlace(f"this device has no place {place!r}")


def parts_of(path):
    """The components of a relative path; ValueError for one that leaves its place."""
    if not isinstance(path, str) or "\0" in path or len(path.encode()) > 4096:
        raise ValueError("not a path")
    parts = [p for p in path.split("/") if p not in ("", ".")]
    if ".." in parts or any(len(p.encode()) > 255 for p in parts):
        raise ValueError("not a path in this place")
    return parts


@contextmanager
def _opened(base, parts, create=False):
    """The folder `parts` below base, held open; no link on the way is followed."""
    with ExitStack() as stack:
        fd = os.open(base, os.O_DIRECTORY | os.O_NOFOLLOW)
        stack.callback(os.close, fd)
        for part in parts:
            if create:
                try:
                    os.mkdir(part, 0o755, dir_fd=fd)
                    os.chown(part, MOBILE, MOBILE, dir_fd=fd, follow_symlinks=False)
                except FileExistsError:
                    pass
            fd = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            stack.callback(os.close, fd)
        yield fd


def listing(root, place, path=""):
    """What a folder holds: [{"name", "kind", "size", "modified"}], folders first. Hidden files
    are left out, as in Files, and links."""
    entries = []
    with _opened(folder(root, place), parts_of(path)) as fd:
        with os.scandir(fd) as found:
            for entry in found:
                if entry.name.startswith("."):
                    continue
                try:
                    st = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if stat.S_ISDIR(st.st_mode):
                    entries.append({"name": entry.name, "kind": "folder", "modified": st.st_mtime})
                elif stat.S_ISREG(st.st_mode):
                    entries.append({"name": entry.name, "kind": "file", "size": st.st_size, "modified": st.st_mtime})
    return sorted(entries, key=lambda e: (e["kind"] != "folder", e["name"].casefold()))


def open_file(root, place, path):
    """A file to read, and its size."""
    parts = parts_of(path)
    if not parts:
        raise ValueError("not a file")
    with _opened(folder(root, place), parts[:-1]) as at:
        fd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=at)
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        os.close(fd)
        raise ValueError("not a file")
    return os.fdopen(fd, "rb"), st.st_size


def make_folder(root, place, path):
    parts = parts_of(path)
    if place == "photos":
        raise ValueError("Photos has no folders")
    with _opened(folder(root, place), parts, create=True):
        pass


def _room(at, size):
    st = os.statvfs(at)
    if st.f_bavail * st.f_frsize < size + KEEP_FREE:
        raise ValueError("not enough space on the device")


def _copy(source, fd, size):
    with os.fdopen(fd, "wb") as out:
        remaining = size
        while remaining:
            chunk = source.read(min(remaining, 1024 * 1024))
            if not chunk:
                raise ValueError("incomplete upload")
            out.write(chunk)
            remaining -= len(chunk)


def free_name(name, taken):
    """`name`, or where that is taken the name Files gives a second one: "Notes 2.txt"."""
    if not taken(name):
        return name
    stem, dot, ending = name.rpartition(".")
    if not stem:
        stem, dot, ending = name, "", ""
    for i in range(2, 10000):
        other = f"{stem} {i}{dot}{ending}"
        if not taken(other):
            return other
    raise ValueError("too many files of that name")


def put(root, place, path, source, size, replace=False, ask=None):
    """Writes a file of `size` bytes from `source`; the folders on its way are made. Returns the name
    it got. ask(token): for a picture, has iOS add the file photos/TOKEN/* to Photos, and gives its
    answer ("ok", or why not)."""
    parts = parts_of(path)
    if not parts:
        raise ValueError("a file needs a name")
    name = parts[-1]
    if place == "photos":
        return _put_photo(root, name, source, size, ask)
    with _opened(folder(root, place), parts[:-1], create=True) as at:
        _room(at, size)
        temp = f".carryseed-{secrets.token_hex(8)}"
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=at)
        try:
            os.fchown(fd, MOBILE, MOBILE)
            _copy(source, fd, size)
            if replace:
                os.replace(temp, name, src_dir_fd=at, dst_dir_fd=at)
                return name
            for _ in range(10):
                chosen = free_name(name, lambda n: _exists(at, n))
                try:  # (link, not rename: a file made meanwhile is not written over)
                    os.link(temp, chosen, src_dir_fd=at, dst_dir_fd=at, follow_symlinks=False)
                    return chosen
                except FileExistsError:
                    continue
            raise ValueError("could not be named")
        finally:
            try:
                os.unlink(temp, dir_fd=at)
            except FileNotFoundError:
                pass


def _exists(at, name):
    try:
        os.stat(name, dir_fd=at, follow_symlinks=False)
        return True
    except FileNotFoundError:
        return False


def _put_photo(root, name, source, size, ask):
    ending = name.rpartition(".")[2].lower()
    if ending not in PICTURES | MOVIES:
        raise ValueError(f"Photos takes pictures and videos, not .{ending}")
    folder(root, "photos")
    base = Path(root) / "private/var/idroid/photos"
    base.mkdir(parents=True, exist_ok=True)
    os.chmod(base, 0o755)
    _room(base, size)
    token = f"{time.time_ns()}-{secrets.token_hex(8)}"
    made = base / token
    made.mkdir()
    try:
        os.chown(made, MOBILE, MOBILE)
        fd = os.open(made / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
        os.fchown(fd, MOBILE, MOBILE)
        _copy(source, fd, size)
        said = ask(token)
        (base / f"{token}.result").unlink(missing_ok=True)
        if said != "ok":
            raise ValueError(said or "iOS does not answer")
        return name
    finally:
        shutil.rmtree(made, ignore_errors=True)


def remove(root, place, path):
    """Deletes a file, or a folder and what it holds."""
    parts = parts_of(path)
    if not parts:
        raise ValueError("a place cannot be deleted")
    if place == "photos":
        raise ValueError("delete pictures in Photos")  # its library would go on naming them
    with _opened(folder(root, place), parts[:-1]) as at:
        if stat.S_ISDIR(os.stat(parts[-1], dir_fd=at, follow_symlinks=False).st_mode):
            shutil.rmtree(parts[-1], dir_fd=at)
        else:
            os.unlink(parts[-1], dir_fd=at)


def why(error):
    """What to tell of an error."""
    if isinstance(error, OSError):
        return {errno.ENOENT: "no such file", errno.ENOTDIR: "not a folder", errno.EISDIR: "a folder has that name",
                errno.ELOOP: "not a file", errno.ENOSPC: "not enough space on the device",
                errno.EEXIST: "there is one of that name", errno.ENOTEMPTY: "a folder has that name",
                }.get(error.errno, error.strerror or "failed")
    return str(error)
