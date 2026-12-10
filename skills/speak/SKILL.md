---
name: speak
description: Turn on or turn off the speech of Claude's replies, and control the speech queue (next, back, repeat, skip, pause, resume, stop, clear the queue, status). Use when the user asks to turn speech, voice, or reading aloud on or off, asks Claude to stop talking or be quiet, asks for the next or previous reply, or asks if speech is on.
---

# Speech output

A Stop hook puts each reply in a speech queue. One worker reads the queue aloud with the
macOS `say` command, one reply at a time. Replies from all sessions go into the same queue.
The hook and the worker speak only while the flag file `~/.claude/speak-on` exists.

## The control command

The control command is `speakctl`. Use the first path that exists:

1. `~/.claude/speak/speakctl` (the hook makes this symlink when it queues a reply).
2. `${CLAUDE_PLUGIN_ROOT}/scripts/speakctl`.

If `${CLAUDE_PLUGIN_ROOT}` is not filled in and path 1 does not exist, find the file
`scripts/speakctl` under `~/.claude/plugins`.

In the table, `speakctl` is the path that you found.

| The user says | Run |
|---|---|
| "turn speech on" | `touch ~/.claude/speak-on` |
| "turn speech off" | `rm -f ~/.claude/speak-on` and then `speakctl clear` |
| "next" | `speakctl next` |
| "back", "repeat", "say that again" | `speakctl back` |
| "skip" (this session, this conversation) | `speakctl skip` |
| "pause", "stop", "be quiet" | `speakctl pause on` |
| "resume", "continue" | `speakctl pause off` |
| "clear the queue" | `speakctl clear` |
| "what is in the queue", "status" | `speakctl status` |
| "is speech on?" | `test -f ~/.claude/speak-on` |

- `speakctl back` again goes one more reply back.
- `speakctl skip` stops the current reply and skips all queued replies of the same session.
- `speakctl pause` without an argument toggles between pause and resume.
- After a command, tell the user the result in one short sentence.

## Replies while speech is on

- Keep replies short and conversational.
- Do not use tables.
- Put code in code blocks. The hook does not read code blocks aloud.
- Do not answer a speech control command with a long reply. The reply also goes into the queue.
