# flick-agent

The small command that [Flick](https://flick-site.yangchanhee11.workers.dev) puts in your coding agent's hooks (Claude Code, Codex, Cursor, Antigravity). This is its complete source, so you can read what runs before you connect it. The Flick app itself is closed source.

## Install Flick

flick-agent does nothing useful on its own: it comes inside [Flick](https://github.com/lolpopach/flick-mac), a Mac menu bar app that is free for now. Paste this one line into **Terminal**:

```bash
curl -fsSL https://flick-site.yangchanhee11.workers.dev/install.sh | bash
```

Then turn on agent alerts in Settings → Coding & Agents. [Read the script](https://flick-site.yangchanhee11.workers.dev/install.sh) before you run it.

## What it does

1. The agent's hook runs `flick-agent claude` (or `codex`, `cursor`, `antigravity`) and passes its hook JSON on standard input.
2. It writes one small file to `~/Library/Application Support/Flick/agent-events/`, readable only by you, and exits. Flick picks the file up and buzzes the trackpad.

The file holds: tool name, session id, event name, notification type, project folder path, the app and terminal tab it runs in, and the time. Prompts, replies and transcript paths are dropped, unless you turn on the mini chat window (below).

## What it doesn't do

- No network code. Check the two Swift files.
- It exits with code 0, so it never blocks your agent through an error. The mini chat window is the one exception.
- It writes nothing if agent alerts are off in Flick (they are off by default).
- It prints nothing, with the two exceptions below. Both are off by default and need you to answer by hand.

## The exception: allow or deny from the screen

If you turn on approvals in Flick (off by default, Claude Code only), a `PermissionRequest` is handled like this:

- The request, including the full command or file change, is written to the same folder so Flick can show it to you.
- It waits for your click, for up to 590 seconds. If Flick doesn't pick it up within 1.5 seconds, it gives up.
- It prints an allow or deny decision only if you clicked one. Otherwise it prints nothing and Claude Code asks in the terminal as usual.
- The request file is deleted when it finishes.

## The exception: reply from the mini chat window

If you turn on the mini chat window in Flick (off by default, Claude Code only), Flick adds one more background hook, `flick-agent claude chat`, to `Stop`:

- Your prompt and Claude's last reply are written to the same folder so Flick can show them. Flick deletes each file as it reads it. If Flick isn't running, flick-agent deletes them within about 1.5 seconds.
- It waits in the background for your reply, for up to an hour. Typing in the app, ending the session, or the app closing Claude Code's input stops it. Closing the window does not, so you can open it again from the session list.
- Only if you send a reply, it prints that reply and exits with code 2, which wakes the idle session (`asyncRewake`). Otherwise it prints nothing and exits with 0.
- One-shot runs such as `claude -p "..."` are skipped.

## Build

macOS 13 or later, Command Line Tools:

    swift build -c release

    echo '{"session_id":"test","hook_event_name":"Stop","cwd":"/tmp/demo"}' | .build/release/flick-agent claude; echo $?

This prints `0` and nothing else. It writes an event only if Flick is installed with agent alerts on.

Code comments are in Korean. The binary inside Flick.app is built from the same files, but signed, so its checksum won't match yours.
