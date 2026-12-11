# speak

A Claude Code plugin. It reads Claude's replies aloud with the macOS `say` command.
Speech is off by default. You turn it on and off when you tell Claude in plain words.

You can have many Claude Code sessions open at the same time. Without a queue, two replies
can play at the same time, or a new reply can cut off the reply that plays.
To prevent this, the replies of all sessions go into one queue. One worker reads the queue aloud,
one reply at a time, in arrival order. A new reply does not cut off the reply that plays.

## Use

Tell Claude what you want in plain words. The `speak` skill runs the related command.

| You say | Result |
|---|---|
| "Turn speech on" | Creates the flag file `~/.claude/speak-on`. Claude then reads each reply aloud. |
| "Turn speech off" | Removes the flag file, stops the current reply, and clears the queue. |
| "Next" | Stops the current reply and plays the next reply in the queue. |
| "Back" or "repeat" | Stops the current reply and plays the previous reply again. |
| "Skip" | Stops the current reply and skips all queued replies of the same session. |
| "Pause", "stop", or "be quiet" | Pauses the speech. |
| "Resume" | Resumes the speech. |
| "Clear the queue" | Stops the current reply and deletes all queued replies. |
| "Is speech on?" | Tells you the status. |

Claude keeps replies short while speech is on. The hook does not read code blocks aloud.

When the repository of a reply is different from the repository of the reply before it,
the worker first says "In <repo>." The first reply after the worker starts also gets this announcement.

## Start sound

The worker plays a short sound before each reply. The sound comes before the repo announcement.
The worker also plays the sound before a reply that `back` plays again, and before a reply that plays after a resume.

The plugin includes a default sound: `sounds/chirp.wav` (a chirp of 0.25 seconds).
The worker finds the sound in this order:

1. The environment variable `CLAUDE_SPEAK_SOUND`, if it is set. An empty value (`CLAUDE_SPEAK_SOUND=`) turns the sound off.
2. The first line of the file `~/.claude/speak/sound`, if the file exists. The value `none` or `off` turns the sound off.
3. The default sound `sounds/chirp.wav` in the plugin directory.

To use a different sound, write the path of an audio file on the first line of the file `~/.claude/speak/sound`.
The path can start with `~`. Example:

```
echo '~/Music/ding.wav' > ~/.claude/speak/sound
```

To turn the sound off, write `none` in the file:

```
echo none > ~/.claude/speak/sound
```

To use the default sound again, remove the file `~/.claude/speak/sound`.
If the audio file does not exist, the worker does not play a sound, and it writes one line to `worker.log`.
The worker reads the setting before each reply, so a change to the file has an effect at the next reply.

The speech starts immediately after the sound. `say` needs about 1.5 seconds to start, so the worker does not
play the sound and then start `say`. With a sound, the worker does these steps for each reply:

1. `say -o` renders the text to a temporary WAV file. The voice and the rate are the same as for `say`.
2. `afconvert` changes the sound to the same WAV format (16-bit, 44100 Hz, mono).
3. The worker joins the sound and the speech into one WAV file.
4. `afplay` plays that file.

The four steps run in one child process. The worker keeps the PID of that process, so `next`, `back`, `skip`,
`pause`, `clear`, and "Turn speech off" stop it at once, in each step.
The worker deletes the temporary files in `tmp/` when the reply ends or stops.
If a step fails, the worker speaks the reply with `say`, without the sound.

## The control command: speakctl

You can also run the control command in a shell. The hook makes the symlink
`~/.claude/speak/speakctl` to `scripts/speakctl` when it queues a reply.

```
speakctl next            # Stop the current reply. Play the next queued reply.
speakctl back            # Stop the current reply. Play the previous reply again.
speakctl skip            # Stop the current reply. Skip the queued replies of its session.
speakctl pause [on|off]  # Pause or resume. Without an argument, toggle.
speakctl resume          # Same as "pause off".
speakctl clear           # Stop the current reply. Delete all queued replies.
speakctl status [--json] # Show the state, the current reply, and the queue.
```

The meaning of each command:

- **next**: The current reply goes to the history with the result `interrupted`.
- **back**: The first `back` plays the newest reply in the history. Each new `back` goes one reply further back.
  At the oldest reply, `back` plays that reply again.
  If a queued reply played, that reply goes back to the start of the queue. It plays again after the replay.
  After the replay, the worker continues with the queue.
- **skip**: If no reply plays, `skip` does nothing. Else the worker uses the `session_id` of the current reply. The current reply and all queued replies with
  that `session_id` go to the history with the result `skipped`. The history keeps them, so `back` can play them.
  To delete them, change `cmd_skip` in `scripts/speak-worker.sh`.
- **pause**: The worker stops `say` (or `afplay`). Resume plays the current reply again from the start, with the repo announcement.
  While the worker is paused, it does not start a new reply and it does not stop for idle time.
  The `say` process cannot pause with `kill -STOP`: the audio continues in a different process.
- **clear**: The current reply goes to the history with the result `interrupted`. The worker deletes all queued replies.
  The history stays.
- **next**, **back**, **skip**, and **clear** also end a pause.
- **status**: Shows `playing`, `paused`, or `idle`, the current reply, and the queue (repo and the first 60 characters).
  `status --json` gives one JSON object with the full text, for programs such as a user interface.

## Controls

The plugin also has a mod (`hooks/register.tsx`). The mod shows the speech queue in each interactive session.

- **The band above the prompt** shows one line, for example:
  `🔊 billing-api · "The tests pass now…" · 2 queued  [ ⏮ ] [ ⏯ ] [ ⏭ ] [ skip ] [ clear ]`.
  When the worker is paused, the line starts with `⏸ paused`.
  The band is hidden when speech is off, or when the queue is idle and empty.
- **The buttons** run `speakctl back`, `pause`, `next`, `skip`, and `clear`.
  In the fullscreen terminal and in the desktop app, click a button.
  You can also press ctrl+x tab to focus the band. Then press a hotkey: `b` (back), `p` (pause), `n` (next), `s` (skip), or `c` (clear).
  Press Esc to go back to the prompt.
- **The status line** shows a short form, for example `🔊 billing-api · 2 queued` or `⏸ 2 queued`.
- **The command `/speak-queue`** shows the state, the current reply, and the queue.

- **Collapse the band**: press ctrl+x ctrl+a. Press it again to show the band.

The mod reads `speakctl status --json` one time each second while the queue has replies.
While the queue is idle, the mod looks only at the `queue/` and `current/` directories each second.
In that state, it runs `speakctl` one time each 10 seconds. When speech is off, the mod does not run `speakctl`.

The poll starts when the session starts. The band also starts the poll when the poll does not run,
for example after `/reload-plugins` or after the engine stopped the timer.
If no status is stored yet, the band reads the status one time before it draws.

After you install or update the plugin, run `/reload-plugins` in each open session.
Without it, a session that was open before does not show the controls.

## How it works

1. The `Stop` hook (`scripts/speak.sh`) runs at the end of each reply. It removes code blocks and markdown symbols.
2. The hook writes one JSON job to `~/.claude/speak/queue/`. It does not speak.
3. If no worker runs, the hook starts the worker (`scripts/speak-worker.sh`) in the background.
   The worker continues after the session ends.
4. The worker plays the jobs one at a time. After a job, the worker moves it to `~/.claude/speak/played/`.
5. The worker stops after 60 seconds with an empty queue.
   It also stops when `~/.claude/speak-on` does not exist.

A lock directory (`worker.lock`) makes sure that only one worker runs. The lock has the PID of the worker.
If that PID is not a live worker, the next hook or `speakctl` call removes the stale lock and starts a new worker.

`speakctl` does not change the queue. It writes a command file into `~/.claude/speak/cmd/`
and starts the worker if no worker runs. The worker reads `cmd/` every 0.2 seconds, also while a reply plays.

## Files

All files are in `~/.claude/speak/` (set `CLAUDE_SPEAK_DIR` to use a different directory).

| File | Content |
|---|---|
| `queue/` | Jobs that wait. One JSON file for each reply: `time`, `session_id`, `repo`, `text`. The file names sort in arrival order. |
| `current/` | The queued job that plays now. |
| `played/` | The history: a maximum of 50 jobs. Each job also has `result` (`played`, `interrupted`, `skipped`, or `expired`) and `ended`. |
| `cmd/` | Commands from `speakctl` that wait for the worker. |
| `tmp/` | Files that are not complete. The scripts write here first, then move the file. With a start sound, also the temporary audio files of the current reply. |
| `worker.lock/` | The worker lock. The file `pid` has the PID of the worker. |
| `state.json` | The state of the worker. `speakctl status` reads it. `play_pid` is the PID of the child process that plays now. |
| `say.txt` | The text that `say` speaks now. |
| `sound` | Optional. The path of the start sound, on the first line, or `none` (no sound). If the file does not exist, the worker uses the default sound of the plugin. |
| `worker.log` | The log of the worker. |
| `speakctl` | A symlink to `scripts/speakctl`. |

## Environment variables

Set these variables before you start Claude Code.

| Variable | Default | Meaning |
|---|---|---|
| `CLAUDE_SAY_VOICE` | the system voice | The voice for `say`. Run `say -v '?'` to see the voices. |
| `CLAUDE_SAY_RATE` | the system rate | The speech rate in words per minute. |
| `CLAUDE_SPEAK_MAX_AGE` | not set | The worker discards queued replies that are older than this number of seconds. They go to the history with the result `expired`. |
| `CLAUDE_SPEAK_IDLE` | `60` | The worker stops after this number of seconds with an empty queue. |
| `CLAUDE_SPEAK_SOUND` | not set | The path of the start sound. If it is not set, the worker reads the file `sound`, else it uses `sounds/chirp.wav`. An empty value turns the sound off. |
| `CLAUDE_SPEAK_DIR` | `~/.claude/speak` | The directory for the queue and the state files. |
| `CLAUDE_SPEAK_FLAG` | `~/.claude/speak-on` | The flag file. Speech is on while this file exists. |

The worker gets its environment from the hook or the `speakctl` call that starts it.

```
export CLAUDE_SAY_VOICE=Samantha
```

## Install

At the prompt of a Claude Code terminal session:

```
/plugin install speak --marketplace giladmanor/claude-speak
```

Press `y` to add the marketplace, then select the **user** scope, so that every session has speech.

From a shell:

```
claude plugin install speak --marketplace giladmanor/claude-speak
```

Then run `/reload-plugins` in each open session.

## Update

From a shell:

```
claude plugin update speak@claude-speak
```

Then run `/reload-plugins` in each open session.

## Permissions (optional)

A plugin cannot add permission rules. To stop the permission prompts, add these rules to
`permissions.allow` in `~/.claude/settings.json`. The rules agree with the commands that the skill runs:

```json
"Bash(touch ~/.claude/speak-on)",
"Bash(rm -f ~/.claude/speak-on)",
"Bash(test -f ~/.claude/speak-on)",
"Bash(~/.claude/speak/speakctl:*)"
```

The last rule applies when the skill uses the symlink `~/.claude/speak/speakctl`.
The hook makes this symlink when it queues the first reply. Before that, the skill runs
`scripts/speakctl` in the plugin directory, and Claude Code asks for permission.

## Requirements

- macOS (the plugin uses `say`; the start sound also uses `afplay`, `afconvert`, and `perl`, which are part of macOS).
- `jq`.
- For the controls: a Claude Code version with mods.
  Without mods, the queue, the worker, `speakctl`, and the skill work, but the band,
  the status line entry, and `/speak-queue` do not show.

## Known limits

- Pause does not pause the audio. It stops `say`, because `say` cannot pause.
  Resume plays the current reply again from the start.
- With a start sound, `say -o` must render all of the text before the sound plays.
  A short reply waits about 1.5 to 2 seconds. A long reply waits longer, for example about 4 seconds for 18 seconds of speech.
  Without a sound, `say` also needs about 1.5 seconds to start.
- The band can show a change up to 1 second late.
  While the queue is idle, the band can show a change up to 10 seconds late.

## Parts

- `hooks/hooks.json`: an async `Stop` hook that runs `scripts/speak.sh`, and the mod module `register.tsx`.
- `scripts/speak.sh`: removes code blocks and markdown symbols, queues the reply, and starts the worker.
- `scripts/speak-worker.sh`: plays the queue, one reply at a time, and does the control commands.
- `scripts/speakctl`: the control command.
- `scripts/speak-lib.sh`: the paths, the lock, and other functions that the scripts share.
- `sounds/chirp.wav`: the default start sound (16-bit, 44100 Hz, mono, 0.25 seconds).
- `skills/speak/SKILL.md`: tells Claude how to turn speech on and off, and how to control the queue.
- `hooks/register.tsx`: the mod. It shows the band, the status line entry, and `/speak-queue`.
- `types/index.d.ts`: the state contract of the mod.
- `tests/controls.test.tsx`: the tests of the mod. Run `claude plugin test .`.
