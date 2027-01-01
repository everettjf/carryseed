#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Manual VM lifecycle acceptance: normal, injected failure and SIGINT; private outputs."""
import argparse
import json
import os
from pathlib import Path
import signal

from lab import CANCELLED, abi, install_cancellation, save, session
from resources import Task


def check(source, revision, output):
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    original = (source / "data.img").stat()
    source_stamp = [original.st_dev, original.st_ino, original.st_size, original.st_mtime_ns]
    results = []
    for mode in ("normal", "failure", "interrupt"):
        folder = output / mode
        caught = None
        try:
            with session(source, revision, folder) as dev:
                assert Task(folder).cleanup(True)["blocked"], "active worker was not protected"
                probe = abi(dev, "pwriteappend")
                save(folder / "abi.json", {"pwriteappend": probe})
                assert probe["status"] == "pass"
                if mode == "normal":
                    dev.snapshot()
                elif mode == "failure":
                    raise RuntimeError("injected lifecycle failure")
                else:
                    os.kill(os.getpid(), signal.SIGINT)
        except RuntimeError as error:
            if mode != "failure" or str(error) != "injected lifecycle failure":
                raise
            caught = "injected failure"
        except KeyboardInterrupt:
            if mode != "interrupt":
                raise
            caught = "SIGINT"
        finally:
            CANCELLED.clear()
        result = json.loads((folder / "cleanup.json").read_text())
        assert result["applied"] and not result["blocked"], result
        assert all(not Path(p).exists() for p in result["removed"])
        assert (folder / "abi.json").is_file()
        assert Task(folder).cleanup(True)["removed"] == []
        if mode == "normal":
            assert (folder / "prepared/data.img").is_file(), "prepared snapshot was lost"
        current = (source / "data.img").stat()
        assert source_stamp == [current.st_dev, current.st_ino, current.st_size, current.st_mtime_ns]
        results.append(dict(mode=mode, caught=caught, passed=True, source_unchanged=True,
                            retained_snapshot=mode == "normal", removed=len(result["removed"])))
        save(output / "lifecycle.json", results)
        print(mode, "PASS", flush=True)


if __name__ == "__main__":
    install_cancellation()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("revision")
    parser.add_argument("output", type=Path)
    check(**vars(parser.parse_args()))
