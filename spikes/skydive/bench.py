#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""tests/agent's tasks done by the prototype, judged the same way (by the device itself).

    spikes/skydive/bench.py device=NAME [-n RUNS] [-t TASK]... [--effort low] [--model M] [--cli]

What a task asks for differs from run to run where an app keeps what the last run left (a sum, a
search). --cli: the same tasks and model by way of `codex exec` with the skill and the `carryseed`
command, to compare with.
"""
import argparse
import json
import os
import random
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "tests/agent"))
from run import judge  # noqa: E402
from skydive import Device, Skydive  # noqa: E402

PLACES = ["Golden Gate Bridge", "Eiffel Tower", "Tokyo Tower", "Big Ben", "Space Needle", "Brooklyn Bridge", "Hoover Dam",
          "Mount Rushmore", "Sydney Opera House", "Statue of Liberty"]
WORDS = ["lighthouse", "volcano", "penguin", "bicycle", "saxophone", "waterfall", "telescope", "origami", "glacier", "windmill"]


def vary(task):
    """The task with something new to ask for."""
    task = dict(task)
    if task["name"] == "calculator":
        a, b = random.randint(23, 98), random.randint(23, 98)
        task["prompt"] = task["prompt"].replace("37 times 49", f"{a} times {b}")
        task["screen"] = f"{a * b // 1000}[,.]?{a * b % 1000:03d}" if a * b >= 1000 else rf"\b{a * b}\b"
    elif task["name"] == "maps-search":
        place = PLACES.pop(random.randrange(len(PLACES)))
        task["prompt"] = task["prompt"].replace("Golden Gate Bridge", place)
        task["screen"] = "(?i)" + place
    elif task["name"] == "safari-search":
        word = WORDS.pop(random.randrange(len(WORDS)))
        task["prompt"] = task["prompt"].replace("lighthouse", word)
        task["screen"] = "(?i)" + word
    return task


def by_cli(prompt, model, effort):
    """The task done as an agent does it today: the skill and the `carryseed` command."""
    with tempfile.TemporaryDirectory() as folder:
        shutil.copy(REPO / "skills/carryseed/SKILL.md", Path(folder) / "AGENTS.md")
        began = time.monotonic()
        done = subprocess.run(["codex", "exec", "--json", "--skip-git-repo-check", "--ephemeral", "-m", model,
                               "-c", f'model_reasoning_effort="{effort}"', "-c", 'service_tier="priority"',
                               "-s", "workspace-write", "-c", "sandbox_workspace_write.network_access=true", prompt],
                              cwd=folder, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
        seconds, answer, actions = time.monotonic() - began, "", 0
        for line in done.stdout.splitlines():
            item = json.loads(line).get("item", {}) if line.startswith("{") else {}
            if item.get("type") == "agent_message":
                answer = item.get("text", "")
            elif item.get("type") == "command_execution" and '"item.completed"' in line:
                actions += 1
        if os.environ.get("SKYDIVE_KEEP"):
            Path(os.environ["SKYDIVE_KEEP"], "cli.jsonl").write_text(done.stdout + done.stderr)
        return answer, {"seconds": seconds, "actions": actions, "turns": actions, "first": None, "model": []}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("device")
    p.add_argument("-n", type=int, default=1)
    p.add_argument("-t", action="append")
    p.add_argument("--effort", default="low")
    p.add_argument("--model", default="gpt-6.1-terra")
    p.add_argument("--tier", default="priority")
    p.add_argument("--cli", action="store_true")
    o = p.parse_args()
    name = o.device.removeprefix("device=")
    device = Device(name)
    tasks = [t for t in json.loads((REPO / "tests/agent/tasks.json").read_text()) if not o.t or t["name"] in o.t]
    runs, good, firsts, models, by_task = 0, 0, [], [], {}
    for task in tasks:
        for run in range(o.n):
            now, token = vary(task), "".join(random.choices("0123456789", k=6))
            device("kill", bundle=task["app"])  # (it opens afresh, not on the page an earlier run left)
            for _ in range(2):
                device("key", name="home")
            prompt = now["prompt"].replace("{token}", token)
            print(f'{task["name"]} run {run + 1}: {prompt}', flush=True)
            runs += 1
            try:
                if o.cli:
                    answer, s = by_cli(prompt, o.model, o.effort)
                else:
                    skydive = Skydive(name, o.model, o.effort, o.tier)
                    skydive.ready()
                    try:
                        answer, s = skydive.run(prompt.replace("In Carryseed, ", ""))
                    finally:
                        skydive.close()
            except Exception as e:
                print("  => FAIL:", repr(e)[:300], flush=True)
                continue
            time.sleep(1)
            problem = "gave up" if answer is None else judge(now, token, answer, device("screen", text=True))
            good += problem is None
            if s["first"]:
                firsts.append(s["first"])
            models += s["model"]
            by_task.setdefault(task["name"], []).append(s["seconds"])
            print(f'  => {"pass" if problem is None else "FAIL: " + problem}  {s["seconds"]:.1f} s, {s["turns"]} looks, {s["actions"]} actions', flush=True)
    m = statistics.median
    print(f"\n{good} of {runs} passed; median task {m([x for v in by_task.values() for x in v]):.1f} s"
          + (f", first action {m(firsts):.2f} s, model to first line {m(models):.2f} s" if firsts else ""))
    for name, seconds in by_task.items():
        print(f"  {name:16} median {m(seconds):5.1f} s  ({', '.join(f'{x:.1f}' for x in seconds)})")


if __name__ == "__main__":
    main()
