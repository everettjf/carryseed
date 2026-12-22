<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Skydive: an agent that acts while it watches (prototype)

GPT-6.1 Terra operates a device in Carryseed, through the user's own Codex sign-in. A prototype to
measure with: it is in no release and has no window of its own.

```sh
codex login                                                     # once
spikes/skydive/skydive.py device="Test 14" "turn on Dark Mode"  # one task
spikes/skydive/bench.py device="Test 14" -n 3                   # tests/agent's tasks, judged by the device
spikes/skydive/bench.py device="Test 14" -n 3 --cli             # the same by `codex exec` and the skill
```

It needs **Let agents control devices** (Settings > Agents) and an app built from this branch.
The pictures of the device's screen, and the text on it, go to OpenAI under the user's account.

## How it works

- **Feed**: the control service's `screen`, about ten times a second, each picture with its text and
  places (Vision, on this Mac). It is a stream for the program; the model gets a picture a turn.
- **Brain**: one `codex app-server` thread a task, kept open; reasoning low, the fast tier. It has
  seen the screen before the task comes, as the first turn is the slow one.
- **Hands**: the answer is a line an action, and each is made as soon as its line is whole.
  - `tap "TEXT"` waits in the feed for the text, so one answer can go through several pages.
  - `tap X Y` names the picture it was chosen on; where the screen changed there, it is not made.
  - `done "ANSWER" if "TEXT"` lets the device prove the end without another turn.
- `"settle": false` on an action (`ControlService.swift`) answers as soon as it is made. Without it
  an action answers when the screen has stood still, more than a second later.

## Measured

2026-12-22, an iPhone 14 device on an M6, GPT-6.1 Terra (low, fast tier) both ways, three runs of
each task, the app ended before each run; median seconds. The prototype's times start once its
session is open and has seen the screen; `codex exec`'s include its start.

| | `codex exec` and the skill | this |
|---|---|---|
| iOS version | 17.6 | 5.6 |
| model name | 16.8 | 5.6 |
| Calculator | 27.5 | 4.7 |
| a note | 17.7 | 5.4 |
| a note in Chinese | 18.0 | 5.4 |
| a reminder | 22.8 | 5.8 |
| Safari search | 18.6 | 9.1 |
| Maps search | 47.3 | 16.2 |
| all, median | 19.3 | 5.7 |
| passed | 24 of 24 | 24 of 24 |

The model's first line came after 0.97 s (median), the first action after 1.17 s.

## Not done

Voice, a window, Stop inside a plan (the device window's Stop refuses the next action), other
models of device, tasks longer than a dozen steps.
