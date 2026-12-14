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
| "Resume" | Resumes the speech. The speech starts again one sentence before the point where it stopped. |
| "Clear the queue" | Stops the current reply and deletes all queued replies. |
| "Is speech on?" | Tells you the status. |
| "Send the speech to the device" | Sets the output mode `file`. Each reply goes to the player command as one WAV file. |
| "Play the speech here" or "stream the speech" | Sets the output mode `stream` (the default). |

Claude keeps replies short while speech is on. The hook does not read code blocks aloud.

## The intro

Before some replies, the worker plays an intro: a short start sound, then "In <repo>.".
The intro tells you that a new reply starts, and from which repository it comes.

The worker plays the intro only when one of these conditions is true:

1. The repository of the reply is different from the repository of the last speech.
2. The last speech ended more than 60 seconds ago (set `CLAUDE_SPEAK_INTRO_GAP` to change this time).
3. The worker has no record of a last speech (the file `last` does not exist).

Else the worker plays no sound and no repo name. It speaks only the reply.
The start sound and the repo name always follow the same rule.
The worker keeps the end time and the repository of the last speech in the file `last`.
Thus the rule also works after the worker stops and starts again.

A reply that `back` plays again, and the part of a reply that plays after a resume, follow the same rule.
For example, `back` immediately after a reply of the same repository plays no intro.
`back` after more than 60 seconds of silence plays the intro.

If the reply has no repository, the intro is only the start sound.
If the start sound is off, the intro is only "In <repo>.".

### The intro cache

The worker keeps one intro file for each repository in `~/.claude/speak/cache/`.
Each file has the start sound and the rendered words "In <repo>." in one WAV file (16-bit, 44100 Hz, mono).
`say -o` renders the words with the same voice and rate as the speech.
The file `intro-<key>.ms` has the length of the intro in milliseconds.

The key is a hash of the repository name, the voice, the rate, the path of the sound, and the time stamp of the sound file.
When one of these items changes, the worker makes a new intro file.
If `CLAUDE_SAY_VOICE` is not set, the key uses the system voice.
The cache keeps the 50 newest intro files. The worker deletes the older files.

## Start sound

The start sound is the first part of the intro.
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

A change to the sound file gives a new intro file in the cache (the key has the path and the time stamp).

## Output modes

The worker has two output modes: `stream` (the default) and `file`.

### stream: play the speech on this Mac

In this mode, `afplay` plays the intro and `say -f` speaks the reply. `say` streams the audio:
it does not wait for the full text. Thus the time to the first audio does not change with the length of the reply.

`say` needs about 1.45 seconds from its start to its first audio. `afplay` needs about 0.2 seconds.
Thus the worker starts `afplay` at once, and starts `say` after this delay:

```
delay = max(0, intro length + afplay latency - say latency + margin)
```

With the default values (`CLAUDE_SPEAK_AFPLAY_LATENCY=200`, `CLAUDE_SPEAK_SAY_LATENCY=1450`,
`CLAUDE_SPEAK_MARGIN=150`) the speech starts about 0.15 seconds after the end of the intro.
The margin prevents an overlap of the words and the intro when `say` starts faster than usual.
An intro of 1.35 seconds gives a delay of 0.25 seconds.
If the intro is shorter than about 1.1 seconds, the delay is 0, and the gap is longer than the margin.

The values in milliseconds were measured on a Mac with the voice Karen.
If you use a different voice, measure the latency again and set `CLAUDE_SPEAK_SAY_LATENCY`.
If the speech overlaps the intro, increase `CLAUDE_SPEAK_MARGIN`. If the gap is too long, decrease it.

**The first reply of a new repository**: the intro is not in the cache yet.
A render of the intro takes about 1.5 seconds, so the worker does not wait for it. It does these steps:

1. `afplay` plays only the start sound, at once.
2. `say` starts at the same time and speaks "In <repo>." and then the reply.
3. After the say latency, a background process renders the intro into the cache for the next time.

Thus the first audio comes at once, and the speech comes as soon as `say` can speak.
The gap between the sound and the speech is longer (about 1.2 seconds) only for this reply.
The background render waits for the say latency, because a render at the same time makes `say` start later.

### file: render one WAV file and give it to a player

In this mode, the worker renders one complete WAV file for each reply, and runs a player command with it.
Use this mode to play the speech on a different device, for example a remote sound unit.
The plugin does not include a device integration. You supply the player command.

For each reply, the worker does these steps:

1. If the intro rule applies, the worker gets the intro from the cache. If it is not in the cache, the worker renders it first.
2. `say -o` renders the full reply to a WAV file.
3. The worker joins the intro and the reply into one WAV file in `tmp/`.
4. The worker runs the player command. The path of the WAV file is the last argument.
5. The worker waits for the player to end. Then it deletes the WAV file.

The player command runs in `bash -c`, so it can have arguments and quotes. The default player is `afplay`.
The time to the first audio is longer in this mode, because `say -o` must render the full text first.

### Change the output mode

The output mode and the player command are persistent settings in files.
The worker reads them before each reply, so a change has an effect at the next reply.
You do not have to restart Claude Code or the worker.

```
speakctl output              # Show the output mode.
speakctl output stream       # Play the speech on this Mac.
speakctl output file         # Render a WAV file for each reply and run the player.
speakctl player              # Show the player command.
speakctl player my-player --host speaker.local   # Set the player command.
speakctl player --reset      # Use the default player (afplay).
```

You can also tell Claude in plain words, for example "send the speech to the device" or "play the speech here".
The `speak` skill then runs the related `speakctl` command.

The file `~/.claude/speak/output` wins over `CLAUDE_SPEAK_OUTPUT`.
The file `~/.claude/speak/player` wins over `CLAUDE_SPEAK_PLAYER`.
Thus `speakctl` can change the mode also when the worker has a different environment.

## Stop the audio at once

Each reply plays in one child process that has its own process group.
The child starts `afplay`, the delay, `say`, the render, and the player in that group.
The worker keeps the ID of the group in `state.json` (`play_pid` and `play_pgid`).

`next`, `back`, `skip`, `pause`, `clear`, and "Turn speech off" stop all processes of the group at once.
This applies during the intro, during the delay before `say`, during the speech, during a render, and during the player.
The worker then deletes the temporary files of the reply in `tmp/`.

If a worker stops with `kill -9`, the next worker stops the process group of the old worker.
It does this only if a process in that group is a subshell of the old worker.

## Pause and resume

`say` cannot pause. Thus `pause` stops the speech, and resume starts a new play of the rest of the reply.

When you pause, the worker finds the position in the reply where the speech stopped:

- **stream mode**: `say` runs with `--interactive`. With this option, `say` writes each word to its output
  when it speaks the word. The worker reads the last word from that output.
  The position counts only the words of the reply. It does not count the intro, the delay, or "In <repo>.".
- **file mode**: the worker estimates the position from the time that the player played.
  It removes the length of the intro and the afplay latency from that time.
  Then it divides by the length of the rendered speech, and multiplies by the length of the text.

The worker then splits the text into sentences. A sentence ends at `.`, `!`, or `?` before a space, or at a line end.
The resume point is the start of the sentence before the sentence that played at the pause.
Thus you hear the end of the reply again with some context.
If the pause was in the first or the second sentence, the resume point is the start of the reply.

The worker keeps the resume point in the job file (`resume`, a byte offset in `text`).
Thus the resume point stays when the worker stops and starts again.
A worker that starts again is not paused. It plays the reply at once, from the resume point.
If you pause again before the first word plays, the resume point does not change.

Only a resume after a pause uses the resume point. `back` and a replay from the history play the reply from the start.
`next`, `skip`, and `clear` move the reply to the history, and the worker removes its resume point.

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
speakctl status [--json] # Show the state, the current reply, the queue, and the output mode.
speakctl output [stream|file]          # Set or show the output mode.
speakctl player [COMMAND...|--reset]   # Set or show the player command for file output.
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
- **pause**: The worker records the point in the reply where the speech stopped. Then it stops the intro, `say`, or the player.
  Resume plays the current reply from the start of the sentence before the sentence that played at the pause.
  If the pause was in the first or the second sentence, resume plays the reply from the start.
  See [Pause and resume](#pause-and-resume). The intro rule applies to the replay.
  While the worker is paused, it does not start a new reply and it does not stop for idle time.
  The `say` process cannot pause with `kill -STOP`: the audio continues in a different process.
- **clear**: The current reply goes to the history with the result `interrupted`. The worker deletes all queued replies.
  The history stays.
- **next**, **back**, **skip**, and **clear** also end a pause.
- **status**: Shows `playing`, `paused`, or `idle`, the current reply, the output mode, and the queue (repo and the first 60 characters).
  `status --json` gives one JSON object with the full text, for programs such as a user interface.
  The object also has `output` (`stream` or `file`) and `player` (the player command).
  `current.resume` is the resume point of the current reply (a byte offset in its text), or `null`.
- **output** and **player**: These commands do not go to the worker. They write the files `output` and `player`.

## Controls

The plugin also has a mod (`hooks/register.tsx`). The mod shows the speech queue in each interactive session.

- **The band above the prompt** has the buttons. The band shows them on its right side, for example:
  `🔊 billing-api  [ ⏮ ] [ ⏯ ] [ ⏭ ] [ skip ] [ clear ]`.
  When the worker is paused, the band shows `⏸ billing-api` and the pause button shows `▶`.
  - The buttons run `speakctl back`, `pause`, `next`, `skip`, and `clear`.
    After a press, the band reads the status again immediately.
  - In the fullscreen terminal and in the desktop app, click a button.
  - In the normal terminal, press ctrl+x tab to move the focus to the band.
    Then press `b` (back), `p` (pause), `n` (next), `s` (skip), or `c` (clear).
    Press Esc to move the focus back to the prompt.
  - Press ctrl+x ctrl+a to collapse the band or to expand it again.
  - The band does not show the text of the reply. The status line shows it.
  - If the band is narrow, the band makes the repo name shorter. Then it shows only the mark.
    If there is no room for the mark, the band shows only the buttons.
  - The band uses its own line above the prompt. The prompt keeps its full width.
- **The status line** shows the text of the current reply, for example
  `🔊 billing-api · "The tests pass now. I changed the…" · 2 queued`.
  When the worker is paused, the line starts with `⏸`.
  The mod cuts the line to about 70 characters, so that it fits on one line of an 80-column terminal.
- **The command `/speak-queue`** shows the state, the current reply, and the queue.

The band and the status line are hidden when speech is off, or when the queue is idle and empty.
The band is also hidden while a survey uses the band.
You can also ask Claude (the `speak` skill), or run `speakctl` in a shell.
For example, run `speakctl pause` or `speakctl next`.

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
| `queue/` | Jobs that wait. One JSON file for each reply: `time`, `session_id`, `repo`, `text`, and after a pause `resume`. The file names sort in arrival order. |
| `current/` | The queued job that plays now. |
| `played/` | The history: a maximum of 50 jobs. Each job also has `result` (`played`, `interrupted`, `skipped`, or `expired`) and `ended`. |
| `cmd/` | Commands from `speakctl` that wait for the worker. |
| `tmp/` | Files that are not complete. The scripts write here first, then move the file. Also the text, the output of `say --interactive`, and the temporary audio files of the current reply. |
| `cache/` | The intro files: `intro-<key>.wav` (the start sound and "In <repo>.") and `intro-<key>.ms` (the length in milliseconds). A maximum of 50 intro files. |
| `last` | The end time (seconds since 1970) and the repository of the last speech, separated by a tab. The intro rule uses it. |
| `output` | Optional. The output mode: `stream` or `file`. `speakctl output` writes it. |
| `player` | Optional. The player command for file output. `speakctl player` writes it. If the file does not exist, the player is `afplay`. |
| `worker.lock/` | The worker lock. The file `pid` has the PID of the worker. |
| `state.json` | The state of the worker. `speakctl status` reads it. `play_pid` is the PID of the child process that plays now. `play_pgid` is its process group (the same number). |
| `say.txt` | A copy of the text of the current reply. |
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
| `CLAUDE_SPEAK_INTRO_GAP` | `60` | The worker plays the intro again when the last speech ended more than this number of seconds ago. |
| `CLAUDE_SPEAK_SAY_LATENCY` | `1450` | The time in milliseconds from the start of `say` to its first audio. Measured with the voice Karen. |
| `CLAUDE_SPEAK_AFPLAY_LATENCY` | `200` | The time in milliseconds from the start of `afplay` to its first audio. |
| `CLAUDE_SPEAK_MARGIN` | `150` | The minimum time in milliseconds between the end of the intro and the start of the speech. |
| `CLAUDE_SPEAK_OUTPUT` | `stream` | The output mode, if the file `output` does not exist: `stream` or `file`. |
| `CLAUDE_SPEAK_PLAYER` | `afplay` | The player command for file output, if the file `player` does not exist. |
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
It also applies to `speakctl output` and `speakctl player`, so Claude can change the output mode without a prompt.
The hook makes this symlink when it queues the first reply. Before that, the skill runs
`scripts/speakctl` in the plugin directory, and Claude Code asks for permission.

## Requirements

- macOS (the plugin uses `say`; the intro also uses `afplay`, `afconvert`, `perl`, and `shasum`, which are part of macOS).
- `jq`.
- For the controls: a Claude Code version with mods.
  Without mods, the queue, the worker, `speakctl`, and the skill work, but the band,
  the status line entry, and `/speak-queue` do not show.

## Known limits

- Pause does not pause the audio. It stops `say`, because `say` cannot pause.
  Resume plays the reply from the start of the sentence before the sentence that played at the pause.
- In stream mode, the position comes from the words that `say --interactive` writes. It is correct to one word.
- In file mode, the position is an estimate from the time of the player. In a test, the error was up to about 0.35 seconds (about one word).
  Near the end of a sentence, the estimate can be in the next sentence or in the previous sentence.
  The estimate does not know the latency of a player other than `afplay`. A player on a different device can make the error larger.
- The sentence split is simple. For example, "e.g. this" or "v1.2. Next" can give a sentence break at an unusual point.
- `say` needs about 1.45 seconds before its first audio. Without an intro, the reply starts after this time.
  With an intro, the intro starts after about 0.3 seconds, and the speech follows it.
  The latency of `say` changes with the voice and with the load of the Mac. The delay before `say` uses a fixed value.
  If `say` starts faster than the value minus the margin, the speech can overlap the end of the intro.
- The first reply of a new repository has a longer gap (about 1.2 seconds) between the sound and the speech.
- In the `file` mode, the time to the first audio increases with the length of the reply,
  because `say -o` must render all of the text first. For example, about 3 seconds for a short reply and about 8 seconds for a long reply.
- The intro cache does not see a change of the system voice when `CLAUDE_SAY_VOICE` is set.
  It does not see a change of the system rate. Delete `cache/` to render the intro files again.
- The band and the status line can show a change up to 1 second late.
  While the queue is idle, they can show a change up to 10 seconds late.

## Parts

- `hooks/hooks.json`: an async `Stop` hook that runs `scripts/speak.sh`, and the mod module `register.tsx`.
- `scripts/speak.sh`: removes code blocks and markdown symbols, queues the reply, and starts the worker.
- `scripts/speak-worker.sh`: plays the queue, one reply at a time, and does the control commands.
  It also makes the intro cache, applies the intro rule, and does the two output modes.
- `scripts/speakctl`: the control command. It also sets the output mode and the player command.
- `scripts/speak-lib.sh`: the paths, the lock, the output settings, and other functions that the scripts share.
- `sounds/chirp.wav`: the default start sound, the first part of the intro (16-bit, 44100 Hz, mono, 0.25 seconds).
- `skills/speak/SKILL.md`: tells Claude how to turn speech on and off, how to control the queue, and how to change the output mode.
- `hooks/register.tsx`: the mod. It shows the band above the prompt, the status line entry, and `/speak-queue`.
- `types/index.d.ts`: the state contract of the mod.
- `tests/controls.test.tsx`: the tests of the mod. Run `claude plugin test .`.
