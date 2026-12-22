#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A prototype: GPT-6.1 Terra operates a device while it watches the screen (README.md here).

    spikes/skydive/skydive.py [device=NAME] "open Settings and turn on Dark Mode"

The model is reached through the user's own Codex sign-in (`codex app-server`), the device through
Carryseed's control socket. Three things run side by side:
  Feed    follows the screen, about ten pictures a second, each with its text and where it is
  Brain   one model turn a look; its answer is read as it is written, a line an action
  Hands   makes each action as soon as its line is whole; a `tap "text"` waits in the feed for the
          text to come, so several steps can be planned in one look
"""
import base64
import json
import os
import queue
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

INSTRUCTIONS = """You operate a phone (iOS) for the user. Each message shows the screen now: a picture, and the text on it as `text @ x,y` in the picture's pixels. Answer ONLY with actions, one a line, no other words. Never use tools, shell or files.

tap "TEXT"         tap the control that reads TEXT (exactly as on the screen). It waits up to 3 s for TEXT to come, so you can write the taps of screens you know come next.
tap X Y            tap a point of THIS picture at once: a control with no text, and every key of a keypad (`tap "TEXT"` is slower). Only for what this picture shows.
swipe up|down|left|right    move the finger that way: `swipe up` shows what is further down
type "TEXT"        type into the focused field; \\n at the end presses Return
key home|return|delete
open BUNDLE        open an app; always quicker than looking for its icon
wait               the screen is still loading: look again
done "ANSWER"      the task is finished and this picture proves it; ANSWER answers the user (or "ok")
done "ANSWER" if "TEXT"    after your last action, when you know the answer already: finished as soon as TEXT is on the screen. TEXT must be something only the finished result shows (not a word you typed into a search field, not a title already there); a few words of one line.

Be quick: write every step you are sure of in one answer (for example: open an app, tap "General", tap "About"). Stop writing where you must see the result first. If the picture already shows the goal, answer done at once. End a plan that finishes the task with `done ... if ...`. Decline optional prompts and permissions unless the task needs them. Never repeat an action that did nothing: do it another way.
Apps: """


class Device:
    """One connection to Carryseed's control socket."""

    def __init__(self, name):
        path = os.environ.get("CARRYSEED_CONTROL_SOCKET") or str(
            Path.home() / "Library/Application Support/Carryseed/control.sock")
        self.name, self.lock = name, threading.Lock()
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.connect(path)
        self.file = self.socket.makefile("rwb")

    def __call__(self, op, **more):
        request = dict(op=op, **more)
        if self.name:
            request["device"] = self.name
        with self.lock:
            self.file.write((json.dumps(request) + "\n").encode())
            self.file.flush()
            return json.loads(self.file.readline())


class Feed(threading.Thread):
    """The screen as it goes: the latest picture, and when it last changed."""

    def __init__(self, name):
        super().__init__(daemon=True)
        self.device, self.cond = Device(name), threading.Condition()
        self.now, self.changed, self.looks, self.going = None, 0.0, 0, True

    def run(self):
        while self.going:
            began = time.monotonic()
            look = self.device("screen", text=True)
            if not look.get("ok"):
                time.sleep(0.2)
                continue
            with self.cond:
                if self.now is None or look["frame"] != self.now["frame"]:
                    self.changed = time.monotonic()
                self.now = look
                self.looks += 1
                self.cond.notify_all()
            time.sleep(max(0, 0.09 - (time.monotonic() - began)))

    def fresh(self, looks=1):
        """A picture taken after this call."""
        with self.cond:
            target = self.looks + looks + 1
            self.cond.wait_for(lambda: self.looks >= target, 5)
            return self.now

    def rest(self, since, first=0.9, quiet=0.14, limit=2.5):
        """The picture once the screen has changed after `since` and stood still for a moment."""
        end = time.monotonic() + limit
        with self.cond:
            while time.monotonic() < end:
                t = time.monotonic()
                if self.changed > since:
                    if t - self.changed >= quiet:
                        break
                elif t - since >= first:
                    break
                self.cond.wait(0.05)
            return self.now


class Brain:
    """GPT over `codex app-server`: one thread a task, a turn a look."""

    def __init__(self, model, effort, tier):
        self.model, self.effort, self.tier, self.id = model, effort, tier, 0
        self.process = subprocess.Popen(["codex", "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.DEVNULL, text=True)
        self.events = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self._ask("initialize", {"clientInfo": {"name": "carryseed-skydive", "title": "Carryseed", "version": "0"}})
        self._send({"method": "initialized", "params": {}})

    def _read(self):
        for line in self.process.stdout:
            if line.startswith("{"):
                self.events.put(json.loads(line))

    def _send(self, message):
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()

    def _ask(self, method, params, timeout=30):
        self.id += 1
        self._send({"id": self.id, "method": method, "params": params})
        while True:
            event = self.events.get(timeout=timeout)
            if event.get("id") == self.id and "method" not in event:
                if "error" in event:
                    raise RuntimeError(event["error"])
                return event["result"]

    def start(self, instructions):
        self.folder = tempfile.mkdtemp(prefix="skydive.")
        started = self._ask("thread/start", {
            "model": self.model, "serviceTier": self.tier, "cwd": self.folder, "approvalPolicy": "never",
            "sandbox": "read-only", "ephemeral": True, "baseInstructions": instructions})
        self.thread, self.turns = started["thread"]["id"], 0

    def lines(self, text, picture):
        """The answer's lines, each as soon as it is whole."""
        self.turns += 1
        file = Path(self.folder) / f"{self.turns}.jpg"
        file.write_bytes(picture)
        self.id += 1
        turn = self.id
        self._send({"id": turn, "method": "turn/start", "params": {
            "threadId": self.thread, "effort": self.effort, "serviceTier": self.tier,
            "input": [{"type": "localImage", "path": str(file), "detail": "original"},
                      {"type": "text", "text": text}]}})
        rest = ""
        while True:
            event = self.events.get(timeout=60)
            if event.get("id") == turn and "error" in event:
                raise RuntimeError(event["error"])
            method = event.get("method")
            if method == "item/agentMessage/delta":
                rest += event["params"].get("delta", "")
                while "\n" in rest:
                    line, rest = rest.split("\n", 1)
                    if line.strip():
                        yield line.strip()
            elif method == "error" and not event["params"].get("willRetry"):
                raise RuntimeError(event["params"])
            elif method == "turn/completed":
                if rest.strip():
                    yield rest.strip()
                return

    def close(self):
        self.process.terminate()


class Lost(Exception):
    """The plan does not fit the screen any more: look again."""


class Hands:
    def __init__(self, name, feed, say):
        self.device, self.feed, self.say = Device(name), feed, say
        self.acted = 0.0  # when the last action was made
        self.proved = False  # the device showed what a planned `done` waited for

    def do(self, op, **more):
        self.acted = time.monotonic()
        answer = self.device(op, settle=False, **more)
        if not answer.get("ok"):
            raise Lost(answer.get("error", "failed"))

    @staticmethod
    def find(look, wanted):
        def plain(s):
            return re.sub(r"[^\w]+", " ", s).strip().casefold()
        want = plain(wanted) or wanted
        texts = look.get("texts", [])
        return ([t for t in texts if t["text"] == wanted] or [t for t in texts if plain(t["text"]) == want]
                or [t for t in texts if want in plain(t["text"]) and len(plain(t["text"])) < 2 * len(want) + 4])

    def tap_text(self, wanted, first):
        """Waits for the text to be on the screen, at one place in two pictures, and taps it."""
        end, last = time.monotonic() + 3, None
        look = self.feed.now if first else self.feed.fresh()
        while True:
            found = self.find(look, wanted)
            if found:
                # (Of several, the lowest: a title has the name of the button that led there.)
                spot = max(found, key=lambda t: t["y"])
                if first or (last and abs(last["x"] - spot["x"]) < 5 and abs(last["y"] - spot["y"]) < 5):
                    break
                last = spot
            else:
                last = None
            if time.monotonic() > end:
                raise Lost(f'no "{wanted}" came on the screen')
            look = self.feed.fresh(0)
        y = spot["y"]
        if look.get("app") == "" and spot["h"] < look["height"] * 0.03:
            y -= 3.2 * spot["h"]  # the Home Screen: the icon above its name takes the tap
        self.do("tap", x=spot["x"], y=y, frame=look["frame"])

    def make(self, line, seen, first):
        """One line of the model's. Returns the answer when it is `done`."""
        m = re.match(r'(\w+)\s*(.*)$', line, re.S)
        verb, rest = m.group(1).lower(), m.group(2).strip()
        try:
            string = json.loads(rest) if rest.startswith('"') else rest
        except ValueError:
            string = rest.strip('"').replace("\\n", "\n")
        if verb == "tap":
            point = re.match(r"(\d+)[ ,]+(\d+)$", rest)
            if point:
                spot = dict(x=int(point.group(1)), y=int(point.group(2)), frame=seen["frame"])
                try:
                    self.do("tap", **spot)
                except Lost:  # a key still lit by the last tap, a page about to stand still
                    time.sleep(0.3)
                    self.do("tap", **spot)
            else:
                self.tap_text(string, first)
        elif verb == "swipe":
            w, h = seen["width"], seen["height"]
            (x, y, x1, y1) = {"up": (.5, .72, .5, .3), "down": (.5, .3, .5, .72),
                              "left": (.85, .5, .15, .5), "right": (.15, .5, .85, .5)}[rest]
            self.do("swipe", x=x * w, y=y * h, x1=x1 * w, y1=y1 * h, duration=0.2)
        elif verb == "type":
            if not first:
                self.feed.rest(self.acted, first=0.5)  # the field the last tap opened
            self.do("type", text=string)
        elif verb == "key":
            self.do("key", name=rest)
        elif verb == "open":
            self.do("open", bundle=rest.strip('"'))
        elif verb == "wait":
            time.sleep(0.4)
        elif verb == "done":
            planned = re.match(r'("(?:[^"\\]|\\.)*")\s+if\s+"(.*)"$', rest)
            if planned:
                end, wanted = time.monotonic() + 3, planned.group(2)
                while not self.find(self.feed.fresh(0), wanted):
                    if time.monotonic() > end:
                        raise Lost(f'not finished: no "{wanted}" came on the screen')
                self.proved = True
                return json.loads(planned.group(1)) or "ok"
            return string or "ok"
        else:
            raise Lost(f"not an action: {line[:60]}")
        return None


class Skydive:
    def __init__(self, device=None, model="gpt-6.1-terra", effort="low", tier="priority", say=print):
        self.name, self.say = device, say
        self.feed = Feed(device)
        self.feed.start()
        self.brain = Brain(model, effort, tier)
        apps = Device(device)("apps").get("apps", [])
        self.apps = ", ".join(f'{a.get("name")}={a.get("bundle")}' for a in apps)

    def describe(self, look):
        texts = "\n".join(f'{t["text"]} @ {t["x"]},{t["y"]}' for t in look.get("texts", []))
        return f'App in front: {look.get("app") or "Home Screen"}\nText:\n{texts}'

    def ready(self):
        """A thread that has seen the screen, before the task comes: the first turn is the slow one."""
        self.brain.start(INSTRUCTIONS + self.apps)
        look = self.feed.fresh()
        list(self.brain.lines("No task yet. Answer: wait\n" + self.describe(look), base64.b64decode(look["image"])))

    def run(self, task, turns=25):
        began, hands, note = time.monotonic(), Hands(self.name, self.feed, self.say), ""
        stats = {"turns": 0, "actions": 0, "model": [], "first": None}
        look = self.feed.fresh(0)
        for _ in range(turns):
            asked, result, did = time.monotonic(), None, []
            stats["turns"] += 1
            prompt = f"Task: {task}\n{note}{self.describe(look)}"
            if os.environ.get("SKYDIVE_KEEP"):  # each picture the model is given, for looking into a run
                Path(os.environ["SKYDIVE_KEEP"], f'{stats["turns"]}.jpg').write_bytes(base64.b64decode(look["image"]))
            lost = None
            for i, line in enumerate(self.brain.lines(prompt, base64.b64decode(look["image"]))):
                if i == 0:
                    stats["model"].append(time.monotonic() - asked)
                if lost or result:
                    continue  # the rest of an answer that no longer fits
                try:
                    result = hands.make(line, look, i == 0)
                    if stats["first"] is None:
                        stats["first"] = time.monotonic() - began
                    stats["actions"] += not line.startswith(("done", "wait"))
                    did.append(line)
                    self.say(f"  {time.monotonic() - began:5.1f} s  {line[:90]}")
                    if result and i and not hands.proved:
                        result = None  # done is for what is seen, not for what is planned
                except Lost as e:
                    lost = f"{line} -> {e}"
                    self.say(f"  {time.monotonic() - began:5.1f} s  LOST {lost[:140]}")
            if result:
                stats["seconds"] = time.monotonic() - began
                return result, stats
            note = "Done since the last picture: " + ("; ".join(did) or "nothing") + ".\n"
            if lost:
                note += f"Failed: {lost}\n"
            look = self.feed.rest(hands.acted)
        stats["seconds"] = time.monotonic() - began
        return None, stats

    def close(self):
        self.feed.going = False
        self.brain.close()


if __name__ == "__main__":
    words = sys.argv[1:]
    device = words.pop(0)[7:] if words and words[0].startswith("device=") else None
    if not words:
        sys.exit(__doc__)
    skydive = Skydive(device)
    skydive.ready()
    answer, stats = skydive.run(" ".join(words))
    print(answer or "gave up", json.dumps({k: [round(x, 2) for x in v] if isinstance(v, list) else round(v or 0, 2) for k, v in stats.items()}))
    skydive.close()
