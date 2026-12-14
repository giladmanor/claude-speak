---
name: speak
description: Turn on or turn off the speech of Claude's replies, control the speech queue (next, back, repeat, skip, pause, resume, stop, clear the queue, status), and change where the speech plays (stream it on this Mac, or send it to a device as a WAV file through a player command). Use when the user asks to turn speech, voice, or reading aloud on or off, asks Claude to stop talking or be quiet, asks for the next or previous reply, asks if speech is on, or asks to send the speech to the device, play the speech here, or stream the speech.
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
| "send the speech to the device", "play the speech on the speaker board" | `speakctl output file` |
| "play the speech here", "stream the speech", "play it on this Mac" | `speakctl output stream` |
| "where does the speech play?", "what is the output mode?" | `speakctl output` |
| "use this player: COMMAND", "send the speech with COMMAND" | `speakctl player COMMAND` |
| "what is the player?" | `speakctl player` |
| "use the default player" | `speakctl player --reset` |

- `speakctl back` again goes one more reply back.
- `speakctl skip` stops the current reply and skips all queued replies of the same session.
- `speakctl pause` without an argument toggles between pause and resume.
- After a pause, resume starts one sentence before the point where the speech stopped.
  `back` plays the reply from the start.
- After a command, tell the user the result in one short sentence.

## Output mode

The output mode tells the worker where the speech plays. The worker reads it before each reply.
A change has an effect at the next reply. Do not restart the session or the worker.

- `stream` (the default): the speech plays on this Mac with `say`.
- `file`: the worker renders one WAV file for each reply. It runs the player command with the path of
  the file as the last argument. The player sends the file to the device, for example an IoT speaker board.

Before you set `file`, run `speakctl player` to see the player command.
If the player is `afplay` (the default), the speech still plays on this Mac.
In that case, ask the user for the player command of the device. Then run `speakctl player COMMAND`.
Do not write a player command for a device yourself. The plugin does not include a device integration.

## Replies while speech is on

- Keep replies short and conversational.
- Do not use tables.
- Put code in code blocks. The hook does not read code blocks aloud.
- Do not answer a speech control command with a long reply. The reply also goes into the queue.
