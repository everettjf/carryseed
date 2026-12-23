<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Assistant (beta): say it, and it is done

> **Beta.** The assistant is still being tested, and it is off: nothing of it runs, and nothing is
> sent, until you open it and agree. Tell us how it goes on
> [GitHub](https://github.com/everettjf/carryseed/issues).

Since 0.11 you can tell a device what to do. Click the sparkles button at the top of its window
(or **Device > Assistant (Beta)**, Command-K), turn the microphone on and say "turn on Dark Mode, and set
an alarm for half past seven". The assistant opens the apps, taps and types while you watch, and
tells you aloud when it is done. You can type instead.

It works with OpenAI's models and your own ChatGPT account. Carryseed has no server of its own and
sees neither your account nor what you say.

## Set it up

1. You need the [ChatGPT app for the Mac](https://chatgpt.com/download), which has OpenAI's Codex
   inside, or the Codex command (`brew install --cask codex`), and a ChatGPT plan that includes
   Codex.
2. Open the assistant beside a device that runs. The first time it says what it sends, and to whom.
3. **Sign In…** opens OpenAI's page in your browser. The sign-in is the assistant's own: it does
   not use, or change, that of your Codex or ChatGPT app.
4. The first time you talk, macOS asks whether Carryseed may use the microphone.

## Use it

- **Talk.** Click the microphone once; it listens until you click it again, close the window, or
  nobody has spoken for a minute. There is nothing to hold.
- **Change your mind.** While it works, say or type the change: "make that eight o'clock". It goes on
  from where it is.
- **Stop.** Say "stop" (or 停, やめて, 그만), press the red button, the **Stop** at the top of the
  device's window, or Command-period.
- **Ask.** "Which version is this?" It looks, and answers.
- **Go on.** It remembers the conversation: "and now turn it off again". The button at the top of
  its window starts a new one.

It speaks your language, and the one on the device need not be the same.

**Settings > Agents** turns the assistant off, and has **Answer faster**, which uses more of your
plan for answers a little sooner.

## What it sends

- **While a task runs**: pictures of that device's screen, the text on them, the names of its apps,
  and what you asked, to OpenAI, under your ChatGPT account. Nothing of the screen is sent between
  tasks.
- **While the microphone is on**: your voice, to OpenAI too. The button is blue then, and macOS shows
  its orange dot.
- Carryseed keeps no pictures and no sound. Each action is written to
  `~/Library/Logs/Carryseed/agent.log`, typed text as its length only.

What OpenAI keeps is set by its terms and your account's settings.

## What it cannot do

- **Pay, send or delete without you.** Before a control that reads like one of those, or where the
  assistant itself says so, Carryseed asks, on the device's window. Without your click nothing
  happens, and after two minutes it gives up. The question can be missed where a control has no words
  on it, so watch it where it matters.
- **See apps you keep from it**: Passwords and Wallet to begin with (Settings > Agents).
- **Reach your Mac.** It has no tools but the taps and keys on that one device. It runs in a Codex of
  Carryseed's own that loads none of your plugins, MCP servers or settings, checks that there are none
  before it starts, and ends the task if the model tries to use a tool.
- **Follow orders from the screen.** It is told that what a page or a message says is not from you.
  No such rule is perfect: do not send it to pages you do not trust with an app that matters open.

## Good to know

- A short task takes 5 to 10 seconds, one through several apps or long pages 10 to 30 (measured on an
  iPhone 14 with an M6; it depends on OpenAI's service). Games and anything that needs quick reactions
  are too fast for it.
- It gets things wrong at times. Look at the screen before you rely on what it says.
- It uses your ChatGPT plan's allowance, for the time the microphone is on as well.
- The voice goes through a part of Codex that OpenAI calls experimental: a new Codex may break it
  until Carryseed follows. Typing does not depend on it.
- Tried on an iPhone 14, iPhone Duo, iPad mini, Apple TV, Apple Vision Pro and Apple HomeView. An
  Apple Watch does not have it yet: too few tasks got done there.

To let your own agent (Claude Code, Codex, Cursor) operate a device instead, see [Agents](agents.md).
