<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
# Assistant (beta): say it, and it is done

> **Beta.** The assistant is still being tested, and it is off: nothing of it runs, and nothing is
> sent, until you open it and agree. Tell us how it goes on
> [GitHub](https://github.com/everettjf/carryseed/issues).

Since 0.11 you can tell a device what to do. Click the sparkles button at the top of its window
(on an iPhone or iPad, move the pointer there and the buttons come;
or **Device > Assistant (Beta)**, Command-K), turn the microphone on and say "turn on Dark Mode, and set
an alarm for half past seven". The assistant opens the apps, taps and types while you watch, and
tells you aloud when it is done. You can type instead.

It works with OpenAI's models and your own ChatGPT account. Carryseed has no server of its own and
sees neither your account nor what you say.

## Turn it on

1. Have the [ChatGPT app for the Mac](https://chatgpt.com/download) or the Codex command
   (`brew install --cask codex`), signed in, with a ChatGPT plan that includes Codex. If you use
   either already, there is nothing to do here.
2. Start a device and click the **sparkles button** at the top of its window. On an iPhone or iPad the
   buttons come when the pointer is near the top.
3. Read what it sends, and to whom, and click **Continue**. That is all: type what you want.
4. To talk, click the microphone. The first time, macOS asks whether Carryseed may use it.

You need not sign in again (since 0.11.1): the ChatGPT app and Codex keep one sign-in on your Mac,
and the assistant uses that. What you see tells you where you are:

| What you see | What it means | What to do |
| --- | --- | --- |
| "Say it, and it is done" and **Continue** | It is off. | Click **Continue** |
| "Codex is needed" | Neither the ChatGPT app nor Codex is on this Mac. | Get one of them, then **Check Again** |
| "Sign in to ChatGPT" | Nobody is signed in to them. | Sign in there, then **Check Again**; or **Sign In in Browser…** for the assistant alone |
| "Use this Mac's sign-in" | You turned it on in 0.11.0, which had a sign-in of its own. | **Use It** |
| The microphone and "Or type" | It is on. | Say or type what you want |

**Turn it off** in **Settings > Agents**, with "Assistant (beta)"; it says there which sign-in is
used, too. Your ChatGPT app and Codex stay signed in.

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
- Carryseed keeps no sound, and no pictures unless you turn on [records](#keep-a-record). Each action is
  written to `~/Library/Logs/Carryseed/agent.log`, typed text as its length only.

What OpenAI keeps is set by its terms and your account's settings.

## Keep a record

To see afterwards what the assistant did, or to show it to someone when it went wrong, turn on
**Settings > Agents > Keep a record of its tasks** (since 0.11.5; it is off at first). After a task,
**Show Record** opens a page with each step, the screen just before it, a ring where it tapped, and
what failed.

- A record stays on your Mac, in `~/Library/Application Support/Carryseed/Records`. Nothing sends it
  anywhere. The newest 50 are kept, and **Delete All…** deletes them.
- The page is one file with its pictures inside. It shows all that was on the screen, and what was
  typed: look it over before you give it to anyone.
- Apps you keep from agents (Passwords, Wallet) are never pictured.
- `carryseed records` lists them for scripts and agents, where agents may see screens.

## When something fails

| What it says | What to do |
| --- | --- |
| "OpenAI cannot be reached" | Check the Mac's connection, and a proxy or VPN if you use one, then click **Try Again**. It keeps trying for 25 seconds by itself. |
| "Your ChatGPT plan's Codex allowance is used up until…" | Wait until then. If your OpenAI account has credits, OpenAI would take those instead: since 0.11.4 the assistant sends nothing until you click **Use Credits**. |
| "Carryseed may not use the microphone" | **Open System Settings**, allow it, and click the microphone again. |
| "The voice could not connect" | A firewall, VPN or network may block it. Typing works without it. |
| "The Codex on this Mac does not offer the voice…" | Update the ChatGPT app or Codex, and Carryseed. Typing works meanwhile. |
| "This Mac's ChatGPT sign-in has ended" | Sign in again in the ChatGPT app or Codex, then **Check Again**. |

## What it cannot do

- **Pay, send or delete without you.** Before a control that reads like one of those, or where the
  assistant itself says so, Carryseed asks, on the device's window. Without your click nothing
  happens, and after two minutes it gives up. The question can be missed where a control has no words
  on it, so watch it where it matters.
- **See apps you keep from it**: Passwords and Wallet to begin with (Settings > Agents).
- **Reach your Mac.** It has no tools but the taps and keys on that one device. It runs in a Codex of
  Carryseed's own that shares only the sign-in with yours: it loads none of your plugins, MCP servers
  or settings, checks that there are none before it starts, and ends the task if the model tries to use
  a tool. Carryseed links to the file with the sign-in and does not read it; Codex does. Where Codex
  is signed in with an API key, or keeps its sign-in in the keychain, the assistant does not use it
  and offers a sign-in of its own.
- **Follow orders from the screen.** It is told that what a page or a message says is not from you.
  No such rule is perfect: do not send it to pages you do not trust with an app that matters open.

## Good to know

- A short task takes 5 to 10 seconds, one through several apps or long pages 10 to 30 (measured on an
  iPhone 14 with an M6; it depends on OpenAI's service). Games and anything that needs quick reactions
  are too fast for it.
- A device in Chinese works too, and so do the two columns of an iPad and an unfolded iPhone Duo
  (since 0.11.6).
- It gets things wrong at times. Look at the screen before you rely on what it says.
- It uses your ChatGPT plan's allowance, for the time the microphone is on as well. Once that is used
  up it asks before it uses credits of your OpenAI account.
- The voice goes through a part of Codex that OpenAI calls experimental: a new Codex may break it
  until Carryseed follows. Typing does not depend on it.
- Tried on an iPhone 14, iPhone 18 Pro, iPhone Duo, iPad Air, iPad mini, Apple TV, Apple Vision Pro and Apple HomeView. An
  Apple Watch does not have it yet: about one task in three failed there.

To let your own agent (Claude Code, Codex, Cursor) operate a device instead, see [Agents](agents.md).
