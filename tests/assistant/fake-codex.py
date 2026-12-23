#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A `codex app-server` with no model and no network behind it, for faults.py.

What it does is told by files in the folder FAKE_CODEX names, read anew for each request:
  mode    how it fails (see `turn` and `voice`), or "ok"
  plan    the lines it answers a task with
  once    the same for one answer alone, `done "over"` after it
  heard   what its voice says it heard, once sound has come (fake-voice.swift is the other end)
It answers what Carryseed asks (tools/mac-panel/Assistant.swift), as Codex 0.177 was seen to.
"""
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

if "--version" in sys.argv:
    sys.exit(print("codex-cli 0.0.0-fake"))
FOLDER = Path(os.environ["FAKE_CODEX"])
writing = threading.Lock()
interrupted = set()
voices = {}


def told(name, otherwise=""):
    try:
        return (FOLDER / name).read_text().strip()
    except OSError:
        return otherwise


def send(message):
    with writing:
        sys.stdout.write(json.dumps(message) + "\n")
        sys.stdout.flush()


def event(method, **params):
    send({"method": method, "params": params})


def turn(thread, number, text):
    mode, ids = told("mode", "ok"), {"threadId": thread, "turnId": number}

    def failed(message, info):
        error = {"message": message, "codexErrorInfo": info}
        event("error", error=error, willRetry=False, **ids)
        event("turn/completed", threadId=thread, turn={"id": number, "status": "failed", "error": error})

    def cut(seconds):
        end = time.time() + seconds
        while time.time() < end and number not in interrupted:
            event("error", error={"message": "Reconnecting... waiting for network",
                                  "codexErrorInfo": {"responseStreamDisconnected": {"httpStatusCode": None}}}, willRetry=True, **ids)
            time.sleep(1)

    if mode == "offline":
        return cut(600)
    if mode == "offline-brief":
        cut(6)
    if mode == "silent":
        return
    if mode == "crash" or mode == "crash-once":
        if mode == "crash-once":
            (FOLDER / "mode").write_text("ok")
        os._exit(1)
    if mode == "usage":
        return failed("You've hit your usage limit. Try again in 3 days.", "usageLimitExceeded")
    if mode == "unauthorized":
        return failed("Your access token could not be refreshed.", "unauthorized")
    if mode == "bad-model":
        return failed("The model is not supported.", "modelNotFound")
    if mode.startswith("status-"):
        return failed("stream failed", {"responseTooManyFailedAttempts": {"httpStatusCode": int(mode[7:])}})
    if mode == "tool" and "Task:" in text:
        return event("item/started", item={"type": "commandExecution", "id": "x"}, **ids)
    answer = told("plan", 'done "ok"') if "Task:" in text else "wait"
    if "Task:" in text and (FOLDER / "once").exists():  # a plan for one answer; what is left of the task is over
        answer = told("once") or 'done "over"'
        if answer == 'done "over"':
            (FOLDER / "once").unlink()
        else:
            (FOLDER / "once").write_text("")
    for line in answer.splitlines():
        if number in interrupted:
            break
        event("item/agentMessage/delta", delta=line + "\n", itemId="m", **ids)
        time.sleep(0.05)
    event("turn/completed", threadId=thread, turn={"id": number, "status": "interrupted" if number in interrupted else "completed"})


def voice(thread, offer):
    mode = told("mode", "ok")
    if mode == "voice-refused":
        return event("thread/realtime/error", threadId=thread, message=json.dumps({"error": {"message": "You have hit the usage limit.", "code": "usage_limit"}}))
    if mode == "voice-offline":
        return event("thread/realtime/error", threadId=thread, message="Connection failed: error sending request")
    if mode == "voice-silent":
        return
    peer = subprocess.Popen([str(FOLDER / "fake-voice")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    voices[thread] = peer
    peer.stdin.write(json.dumps({"sdp": offer, "heard": told("heard")}) + "\n")
    peer.stdin.flush()
    for line in peer.stdout:
        message = json.loads(line)
        if "sdp" in message:
            event("thread/realtime/sdp", threadId=thread, sdp=message["sdp"])
            if mode == "voice-dropped":
                time.sleep(4)
                event("thread/realtime/error", threadId=thread, message="stream closed")
        else:
            with open(FOLDER / "voice.log", "a") as log:
                log.write(line)


threads = 0
for line in sys.stdin:
    asked = json.loads(line)
    method, params, number = asked.get("method"), asked.get("params") or {}, asked.get("id")
    if number is None or method is None:
        continue
    mode, result, error = told("mode", "ok"), {}, None
    if method == "account/read":
        result = {"account": None if mode == "signed-out" else {"type": "apiKey" if mode == "api-key" else "chatgpt", "planType": "plus"}, "requiresOpenaiAuth": True}
    elif method == "account/rateLimits/read":
        used = mode in ("credits", "no-credits")
        result = {"ordinaryUsageAllowed": not used, "rateLimits": {
            "primary": {"usedPercent": 100 if used else 5, "resetsAt": int(time.time()) + 90000}, "secondary": None,
            "credits": {"hasCredits": mode == "credits", "unlimited": False}}}
    elif method == "account/login/start":
        result = {"authUrl": "https://auth.example.invalid/", "loginId": "l"}
    elif method == "thread/start":
        threads += 1
        result = {"thread": {"id": f"{os.getpid()}-{threads}"}}
    elif method == "mcpServerStatus/list":
        result = {"data": [{"name": "x"}] if mode == "mcp" else []}
    elif method == "turn/start":
        if not params["threadId"].startswith(f"{os.getpid()}-"):
            error = {"code": -32600, "message": "thread not found: " + params["threadId"]}
        else:
            name = f"t{number}"
            result = {"turn": {"id": name}}
            text = " ".join(i.get("text", "") for i in params["input"])
            with open(FOLDER / "turns.log", "a") as log:
                log.write(json.dumps({"mode": mode, "task": "Task:" in text, "picture": len(params["input"]) > 1}) + "\n")
            threading.Timer(0.05, turn, (params["threadId"], name, text)).start()
    elif method == "turn/interrupt":
        interrupted.add(params["turnId"])
    elif method == "thread/realtime/start":
        if mode == "voice-missing":
            error = {"code": -32600, "message": "Invalid request: unknown variant `thread/realtime/start`"}
        else:
            threading.Timer(0.05, voice, (params["threadId"], params["transport"]["sdp"])).start()
    elif method == "thread/realtime/appendSpeech":
        with open(FOLDER / "voice.log", "a") as log:
            log.write(json.dumps({"told": params["text"]}) + "\n")
    elif method == "thread/realtime/stop":
        peer = voices.pop(params["threadId"], None)
        if peer:
            peer.terminate()
    send({"id": number, "error": error} if error else {"id": number, "result": result})
for peer in voices.values():
    peer.terminate()
