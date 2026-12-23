#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""What the assistant says when something of it fails: no connection, no allowance, another Codex.

    tests/assistant/faults.py setup FOLDER       make the folder, and print the app's environment
    tests/assistant/faults.py run FOLDER device=NAME [CASE]...

No model and no account are used: fake-codex.py is the app's Codex, fake-voice.swift the voice's
other end, and a sound file made by `say` the microphone. The app must be a test build's process
started with the environment `setup` prints and CARRYSEED_AGENT=develop, with a running iPhone.
"""
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
PLAN = 'open com.apple.Preferences\ntap "General"\ntap "About"\ndone "It is there." if "Model Name"'
OFFLINE = "OpenAI cannot be reached"
# name, mode, kind of request, what must be answered or shown, and within how many seconds
CASES = [
    ("task", "ok", "ask", "It is there", 25),
    ("offline", "offline", "ask", OFFLINE, 35),
    ("offline-brief", "offline-brief", "ask", "It is there", 45),
    ("crash", "crash", "ask", "Codex ended", 15),
    ("after-crash", "ok", "ask", "It is there", 25),
    ("crash-once", "crash-once", "ask", "It is there|Codex ended", 25),
    ("usage", "usage", "ask", "allowance is used up", 10),
    ("bad-model", "bad-model", "ask", "does not offer", 10),
    ("503", "status-503", "ask", r"has a problem \(error 503\)", 10),
    ("403", "status-403", "ask", "VPN or proxy", 10),
    ("tools", "mcp", "ask", "must not have", 10),
    ("tool-call", "tool", "ask", "does not allow", 15),
    ("voice", "ok", "talk", "(?s)Open About.*It is there", 30),
    ("voice-refused", "voice-refused", "talk", "no more voice for now", 12),
    ("voice-offline", "voice-offline", "talk", OFFLINE, 12),
    ("voice-missing", "voice-missing", "talk", "does not offer the voice", 12),
    ("voice-silent", "voice-silent", "talk", "did not answer", 26),
    ("voice-dropped", "voice-dropped", "talk", "The voice failed: stream closed", 14),
    ("unauthorized", "unauthorized", "ask", "sign in again|signed out", 10),  # (no voice after this: the panel waits for a sign-in)
    ("credits-1", "credits", "ask", "It is there", 25),  # (the task before OpenAI said so)
    ("credits-2", "credits", "ask", "not agreed to use credits", 3),
]


def main():
    if sys.argv[1:2] == ["setup"]:
        folder = Path(sys.argv[2])
        folder.mkdir(parents=True, exist_ok=True)
        subprocess.run(["swiftc", "-O", str(HERE / "fake-voice.swift"), "-o", str(folder / "fake-voice")], check=True)
        shutil.copy(HERE / "fake-codex.py", folder / "codex")
        (folder / "codex").chmod(0o755)
        subprocess.run(["say", "-o", str(folder / "said.wav"), "--data-format=LEI16@24000", "Open the About page, please."], check=True)
        return print(f"FAKE_CODEX={folder} CARRYSEED_CODEX={folder}/codex")
    folder, device, only = Path(sys.argv[2]), sys.argv[3], sys.argv[4:]
    good = ran = 0
    for name, mode, kind, wanted, limit in CASES:
        if only and name not in only:
            continue
        ran += 1
        (folder / "plan").write_text(PLAN)
        (folder / "heard").write_text("Open About")
        for reset in (["kill", device, "bundle=com.apple.Preferences"], ["key", device, "name=home"]):
            subprocess.run(["carryseed", *reset], capture_output=True, timeout=60)
        (folder / "mode").write_text(mode)
        more = ["text=Open About", "show=true"] if kind == "ask" else [f"file={folder}/said.wav", f"seconds={limit}"]
        began = time.monotonic()
        done = subprocess.run(["carryseed", kind, device, *more], capture_output=True, text=True, timeout=200)
        took = time.monotonic() - began
        fits = bool(re.search(wanted, done.stdout)) and took <= limit + 2
        good += fits
        print(f'{"pass" if fits else "FAIL"}  {name:14} {took:5.1f} s', "" if fits else done.stdout[-700:] + done.stderr[-300:], flush=True)
        (folder / "mode").write_text("ok")
        time.sleep(1.5)
    print(f"{good} of {ran}")
    sys.exit(good != ran)


main()
