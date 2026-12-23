#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Whether the assistant's hands do on a device what a model would tell them: no model is used.

    tests/assistant/hands.py FOLDER device=NAME phone|chinese|wide [CASE]...

Each case is one answer as the model writes it (fake-codex.py gives it), judged by the device's
screen afterwards. FOLDER and the app's environment are those of `faults.py setup`. "chinese" needs
the device in Simplified Chinese with its pinyin keyboard, "wide" an iPad or an unfolded iPhone Duo.
Start the app anew after faults.py, whose last case leaves it without an allowance.
"""
import json
import random
import re
import subprocess
import sys
import time
from pathlib import Path

SETTINGS, NOTES, SAFARI, CLOCK = "com.apple.Preferences", "com.apple.mobilenotes", "com.apple.mobilesafari", "com.apple.mobiletimer"
TOKEN = str(random.randint(1000, 9999))
CASES = {
    "phone": [
        ("about", SETTINGS, 'tap "General"\ntap "About"', "Model Name"),
        ("storage", SETTINGS, 'tap "General"\ntap "iPhone Storage"\nwait\nwait', "(?m)^iPhone Storage"),
        ("find", SETTINGS, 'find "Privacy & Security"\nfind "Microphone"', r"requested access to the\s+microphone"),
        ("search", SETTINGS, 'tap "Search"\ntype "one-handed"\ntap "One-Handed Keyboard"\nwait', "(?s)One-Handed Keyboard.*(Off|Left|Right)"),
        ("home-first", SETTINGS, 'key home\nopen com.apple.Preferences\nfind "Developer"\nwait', "(?i)developer"),
        ("timer", CLOCK, 'tap "Timers"\nwait', "(?s)min.*hours|hours.*min"),
        ("address", SAFARI, 'tap "Search or enter website name"\ntype "example.com\\n"\nwait\nwait\nwait\nwait', "documentation examples"),
    ],
    "chinese": [
        ("about", SETTINGS, 'tap "通用"\ntap "关于本机"\nwait', "型号名称"),
        ("storage", SETTINGS, 'tap "通用"\ntap "iPhone储存空间"\nwait\nwait', "已使用"),
        ("other-name", SETTINGS, 'find "隐私与安全性"\nfind "麦克风"\nwait', "App ?Clips|轻App|请求访问麦克风|访问麦克风"),
        ("search", SETTINGS, 'tap "搜索"\ntype "自动锁定"\ntap "自动锁定"\nwait', "(?s)30 ?秒.*永不"),
        ("address", SAFARI, 'tap "搜索或输入网站"\ntype "example.com\\n"\nwait\nwait\nwait\nwait', "documentation examples"),
        ("latin", SETTINGS, f'tap "搜索"\ntype "apples {TOKEN} test"\nwait\nwait', f"apples {TOKEN} test"),
    ],
    "wide": [
        ("about", SETTINGS, 'tap "General"\ntap "About"\nwait', "Model Name"),
        ("both-lists", SETTINGS, 'find "Privacy & Security"\nfind "Microphone"\nwait', r"requested access to the\s+microphone"),
        ("right-page", SETTINGS, 'tap "General"\nfind "Keyboard"\nfind "Dictation"\nwait', "Dictation"),
        ("apps", SETTINGS, 'find "Apps"\nfind "Calendar"\nwait', "how your calendar appears"),
    ],
}


def carryseed(*arguments):
    done = subprocess.run(["carryseed", *arguments], capture_output=True, text=True, timeout=300)
    return json.loads(done.stdout or "{}")


def main():
    folder, device, group, only = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
    (folder / "mode").write_text("ok")
    good = ran = 0
    for name, app, plan, wanted in CASES[group]:
        if only and name not in only:
            continue
        ran += 1
        carryseed("kill", device, "bundle=" + app)
        carryseed("key", device, "name=home")
        time.sleep(2)
        if name == "address":  # Safari comes back to the page it had, where the field has no such words
            field = re.search('"(.*?)"', plan)[1]
            carryseed("open", device, "bundle=" + app)
            if not carryseed("wait", device, "text=" + field, "timeout=8").get("ok"):
                print(f"skip  {name:12} Safari has a page open: close its tabs to run this one", flush=True)
                ran -= 1
                continue
        (folder / "once").write_text(f"open {app}\n{plan}")
        did = carryseed("ask", device, "text=" + name, "show=true")
        time.sleep(1)
        look = carryseed("screen", device, "image=false")
        text = "\n".join(t["text"] for t in look.get("texts", []))
        fits = not did.get("lost") and "problem" not in did and re.search(wanted, text)
        good += bool(fits)
        print(f'{"pass" if fits else "FAIL"}  {name:12} {did.get("seconds", 0):5.1f} s', "" if fits else f"\n{did}\n{text[:600]}", flush=True)
    (folder / "once").unlink(missing_ok=True)
    print(f"{good} of {ran}")
    sys.exit(good != ran)


main()
