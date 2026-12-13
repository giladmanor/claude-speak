#!/bin/bash
# Speech worker: play the jobs in ~/.claude/speak/queue/ one at a time, in arrival order.
# Only one worker runs at a time (mkdir lock). The hook and speakctl start it when necessary.
#
# Control channel: speakctl writes one file for each command into cmd/.
# The worker polls cmd/ every 0.2 seconds, also while a job plays, so a command takes effect quickly.
#
# The intro: the start sound, then "In <repo>.", in one cached WAV file for each repo (cache/).
# The worker plays the intro only when the repo is different from the repo of the last speech,
# or when the last speech ended more than CLAUDE_SPEAK_INTRO_GAP seconds ago (the file "last").
#
# Output "stream" (the default): afplay plays the intro, and say -f speaks the text.
# say needs some time before its first audio (SAY_LATENCY). Thus the worker starts say after this delay:
#   delay = max(0, intro length + AFPLAY_LATENCY - SAY_LATENCY + MARGIN)
# Then the speech starts immediately after the intro, and the two do not overlap.
# If the intro is not in the cache yet, the worker plays only the start sound, adds "In <repo>."
# to the say text, and makes the cached intro in the background for the next time.
#
# Output "file": the worker renders the intro and the full text into one WAV file.
# Then it runs the player command with the path of that file as the last argument.
#
# Each job plays in one child process with its own process group (play_pid = the group ID).
# A command stops all processes of the group at once: afplay, the delay, say, or the player.
# Only the worker changes queue/, current/, and played/ (the hook only adds to queue/).
#
# Environment:
#   CLAUDE_SAY_VOICE           voice for say (optional)
#   CLAUDE_SAY_RATE            words per minute for say (optional)
#   CLAUDE_SPEAK_MAX_AGE       discard queued jobs older than this number of seconds (optional)
#   CLAUDE_SPEAK_IDLE          seconds with an empty queue before the worker exits (default 60)
#   CLAUDE_SPEAK_SOUND         start sound (optional). If it is not set, the worker reads the path from
#                              the file sound in the speak directory. If that file does not exist,
#                              the worker uses the bundled sounds/chirp.wav. An empty value = no sound.
#   CLAUDE_SPEAK_INTRO_GAP     seconds of silence after which the intro plays again (default 60)
#   CLAUDE_SPEAK_SAY_LATENCY   milliseconds from the start of say to its first audio (default 1450)
#   CLAUDE_SPEAK_AFPLAY_LATENCY milliseconds from the start of afplay to its first audio (default 200)
#   CLAUDE_SPEAK_MARGIN        milliseconds of safety between the intro and the speech (default 150)
#   CLAUDE_SPEAK_OUTPUT        "stream" or "file", if the file output does not exist (default stream)
#   CLAUDE_SPEAK_PLAYER        player command for file output, if the file player does not exist
#                              (default afplay)

here=$(cd -P "$(dirname "$0")" && pwd)
. "$here/speak-lib.sh"

# The default start sound, bundled with the plugin (<plugin root>/sounds/chirp.wav).
DEFAULT_SOUND=$(cd -P "$here/.." && pwd)/sounds/chirp.wav

POLL=0.2
IDLE_LIMIT=${CLAUDE_SPEAK_IDLE:-60}
MAX_AGE=${CLAUDE_SPEAK_MAX_AGE:-}
INTRO_GAP=${CLAUDE_SPEAK_INTRO_GAP:-60}
SAY_LATENCY=${CLAUDE_SPEAK_SAY_LATENCY:-1450}
AFPLAY_LATENCY=${CLAUDE_SPEAK_AFPLAY_LATENCY:-200}
MARGIN=${CLAUDE_SPEAK_MARGIN:-150}
CACHE_MAX=50                  # the number of intro files that the cache keeps
WAV_FORMAT=LEI16@44100        # the format of all rendered audio (16-bit, 44100 Hz)

speak_mkdirs
mkdir -p "$SPEAK_CACHE"
speak_lock_acquire || exit 0

cur=          # path of the job that plays now (in current/ or in played/)
cur_src=      # "queue" or "history"
cur_repo=
cur_session=
play_pid=     # PID of the child that plays the current job; also its process group ID
paused=0
state_line=
sound_warned= # the missing sound file that the log already shows
play_count=0  # number of jobs that this worker started; gives each job its own temporary file names
say_args=()   # the voice and rate options for say

log() { printf '%s worker[%s]: %s\n' "$(date '+%F %T')" $$ "$*" >&2; }

# Write state.json atomically. Do it only when the state changes.
write_state() {
  local st=idle
  [ -n "$cur" ] && st=playing
  [ "$paused" = 1 ] && st=paused
  local line="$st|$cur|$play_pid"
  [ "$line" = "$state_line" ] && return
  state_line=$line
  jq -n --arg state "$st" --argjson pid $$ --arg play_pid "$play_pid" \
    --arg file "$cur" --arg source "$cur_src" \
    '{state: $state, worker_pid: $pid,
      play_pid: (if $play_pid == "" then null else ($play_pid | tonumber) end),
      play_pgid: (if $play_pid == "" then null else ($play_pid | tonumber) end),
      current: (if $file == "" then null else {file: $file, source: $source} end)}' \
    > "$SPEAK_TMP/state.$$" && mv -f "$SPEAK_TMP/state.$$" "$SPEAK_STATE"
}

# Record the end of a speech: the time (seconds) and the repo. The intro rule uses this file.
# The file stays when the worker stops, so the rule also works after a restart.
write_last() {
  printf '%s\t%s\n' "$(date +%s)" "$1" > "$SPEAK_TMP/last.$$" && mv -f "$SPEAK_TMP/last.$$" "$SPEAK_LAST"
}

# Stop the child that plays, and all processes in its group. Delete its temporary audio files.
stop_play() {
  if [ -n "$play_pid" ]; then
    kill -TERM -- -"$play_pid" 2>/dev/null || kill "$play_pid" 2>/dev/null
    wait "$play_pid" 2>/dev/null
    play_pid=
    write_last "$cur_repo"
  fi
  rm -f "$SPEAK_TMP/play.$$".*
}

# Delete the oldest history items, so that a maximum of SPEAK_HISTORY_MAX items stay.
trim_history() {
  local files=("$SPEAK_PLAYED"/*.json)
  [ -e "${files[0]}" ] || return
  local extra=$(( ${#files[@]} - SPEAK_HISTORY_MAX )) i
  for (( i = 0; i < extra; i++ )); do rm -f "${files[$i]}"; done
}

# Move a job file into played/ and record the result (played, interrupted, skipped, expired).
to_history() {
  local f=$1 result=$2 name
  name=$(basename "$f")
  jq --arg r "$result" '.result = $r | .ended = now' "$f" > "$SPEAK_TMP/$name.h" 2>/dev/null &&
    mv -f "$SPEAK_TMP/$name.h" "$SPEAK_PLAYED/$name" && rm -f "$f"
  trim_history
}

clear_cur() { cur= cur_src= cur_repo= cur_session=; }

# Stop the current job. A queue job goes to history with RESULT, or back to the queue if RESULT is "requeue".
drop_cur() {
  local result=$1
  stop_play
  [ -n "$cur" ] || return
  if [ "$cur_src" = queue ]; then
    if [ "$result" = requeue ]; then
      mv -f "$cur" "$SPEAK_QUEUE/" 2>/dev/null
    else
      to_history "$cur" "$result"
    fi
  fi
  clear_cur
}

load_cur() {
  cur=$1 cur_src=$2
  local fields
  fields=$(jq -r '[.repo // "", .session_id // ""] | @tsv' "$cur" 2>/dev/null)
  cur_repo=${fields%%$'\t'*}
  cur_session=${fields#*$'\t'}
}

# Take the oldest job from the queue into current/. Discard jobs older than MAX_AGE.
pick_next() {
  local f age now
  now=$(date +%s)
  for f in "$SPEAK_QUEUE"/*.json; do
    [ -e "$f" ] || return 1
    if [ -n "$MAX_AGE" ]; then
      age=$(( now - 10#$(basename "$f" | cut -c1-10) ))
      if [ "$age" -gt "$MAX_AGE" ]; then
        log "expired $(basename "$f") (age ${age}s)"
        to_history "$f" expired
        continue
      fi
    fi
    mv "$f" "$SPEAK_CURRENT/" 2>/dev/null || continue
    load_cur "$SPEAK_CURRENT/$(basename "$f")" queue
    return 0
  done
  return 1
}

# Set sound to the path of the start sound, or to nothing. The order:
#   1. CLAUDE_SPEAK_SOUND, if it is set. An empty value = no sound.
#   2. The first line of the file sound in SPEAK_DIR, if the file exists. Empty, "none", or "off" = no sound.
#   3. The bundled sound (DEFAULT_SOUND).
# The path can start with ~. If the audio file does not exist, write one log line and set nothing.
# Do not call this function in $( ): sound_warned must stay in the worker.
find_sound() {
  local p=
  sound=
  if [ -n "${CLAUDE_SPEAK_SOUND+set}" ]; then
    p=$CLAUDE_SPEAK_SOUND
  elif [ -f "$SPEAK_DIR/sound" ]; then
    read -r p < "$SPEAK_DIR/sound"
    case $p in none | off) p= ;; esac
  else
    p=$DEFAULT_SOUND
  fi
  [ -n "$p" ] || return 0
  case $p in "~") p=$HOME ;; "~/"*) p=$HOME/${p#"~/"} ;; esac
  if [ ! -f "$p" ]; then
    [ "$sound_warned" = "$p" ] || log "sound file not found: $p (no start sound)"
    sound_warned=$p
    return 0
  fi
  sound_warned=
  sound=$p
}

# Join WAV files with the same format into one WAV file: join_wav OUT IN...
# Print the length of OUT in milliseconds.
join_wav() {
  perl -e '
    my ($out, @in) = @ARGV;
    my ($fmt, $pcm) = (undef, "");
    for my $f (@in) {
      open(my $h, "<:raw", $f) or die "$f: $!\n";
      my $d = do { local $/; <$h> };
      close $h;
      substr($d, 0, 4) eq "RIFF" && substr($d, 8, 4) eq "WAVE" or die "$f: not a WAV file\n";
      my ($p, $ffmt, $data) = (12);
      while ($p + 8 <= length $d) {
        my ($id, $n) = unpack("a4 V", substr($d, $p, 8));
        $ffmt = substr($d, $p + 8, $n) if $id eq "fmt ";
        if ($id eq "data") { $data = substr($d, $p + 8, $n); last }
        $p += 8 + $n + ($n & 1);
      }
      defined $ffmt && defined $data or die "$f: no fmt or data chunk\n";
      $fmt //= $ffmt;
      $ffmt eq $fmt or die "$f: the format is different\n";
      $pcm .= $data;
    }
    open(my $o, ">:raw", $out) or die "$out: $!\n";
    print $o "RIFF", pack("V", 20 + length($fmt) + length($pcm)), "WAVE",
      "fmt ", pack("V", length $fmt), $fmt, "data", pack("V", length $pcm), $pcm;
    close $o or die "$out: $!\n";
    my $rate = unpack("V", substr($fmt, 8, 4)) || 1;
    printf "%d\n", length($pcm) * 1000 / $rate;
  ' "$@"
}

# Set say_args to the voice and rate options. Set voice_key to the voice (or the system voice) and the rate.
set_voice() {
  say_args=()
  [ -n "$CLAUDE_SAY_VOICE" ] && say_args+=(-v "$CLAUDE_SAY_VOICE")
  [ -n "$CLAUDE_SAY_RATE" ] && say_args+=(-r "$CLAUDE_SAY_RATE")
  local v=$CLAUDE_SAY_VOICE
  [ -n "$v" ] || v="system:$(defaults read com.apple.speech.voice.prefs SelectedVoiceName 2>/dev/null)"
  voice_key="$v|${CLAUDE_SAY_RATE:-}"
}

ms_to_s() { printf '%d.%03d' $(($1 / 1000)) $(($1 % 1000)); }

# Print the cache path (without the extension) of the intro for REPO and SOUND.
# The key has the repo, the voice, the rate, and the sound path and time stamp. A change gives a new file.
intro_base() {
  local repo=$1 snd=$2 mtime= h
  [ -n "$snd" ] && mtime=$(stat -f %m "$snd" 2>/dev/null)
  h=$(printf 'v1\n%s\n%s\n%s\n%s\n' "$repo" "$voice_key" "$snd" "$mtime" | shasum | cut -c1-16)
  printf '%s/intro-%s' "$SPEAK_CACHE" "$h"
}

# Make the intro file BASE.wav and its length in BASE.ms: build_intro BASE REPO SOUND.
# The sound comes first, then "In REPO.". The function writes to tmp/ first, then moves the files.
build_intro() {
  local base=$1 repo=$2 snd=$3 t parts=() ms
  t="$SPEAK_TMP/intro.$$.$RANDOM"
  if [ -n "$snd" ]; then
    afconvert -f WAVE -d "$WAV_FORMAT" -c 1 "$snd" "$t.sound.wav" 2>/dev/null || { rm -f "$t".*; return 1; }
    parts+=("$t.sound.wav")
  fi
  if [ -n "$repo" ]; then
    say "${say_args[@]}" --file-format=WAVE --data-format="$WAV_FORMAT" -o "$t.repo.wav" "In $repo." ||
      { rm -f "$t".*; return 1; }
    parts+=("$t.repo.wav")
  fi
  ms=$(join_wav "$t.wav" "${parts[@]}") || { rm -f "$t".*; return 1; }
  echo "$ms" > "$t.ms"
  mv -f "$t.ms" "$base.ms" && mv -f "$t.wav" "$base.wav"
  rm -f "$t".*
  # Keep the newest CACHE_MAX intro files.
  ls -t "$SPEAK_CACHE"/intro-*.wav 2>/dev/null | tail -n +$((CACHE_MAX + 1)) | while read -r f; do
    rm -f "$f" "${f%.wav}.ms"
  done
}

# Make the intro in the background, if no other process makes it now.
# Wait SAY_LATENCY first: a render at the same time as the start of say makes say start later.
build_intro_bg() {
  local base=$1
  mkdir "$base.lock" 2>/dev/null || {
    # A lock older than 60 seconds is stale.
    [ $(( $(date +%s) - $(stat -f %m "$base.lock" 2>/dev/null || echo 0) )) -gt 60 ] || return 0
  }
  (
    sleep "$(ms_to_s "$SAY_LATENCY")"
    build_intro "$@" || log "intro render failed: $2"
    rmdir "$base.lock" 2>/dev/null
  ) < /dev/null &
}

# Return 0 if the job must start with the intro.
# The rule: the repo is different from the repo of the last speech, or the last speech ended
# more than INTRO_GAP seconds ago, or there is no record of a last speech.
intro_wanted() {
  local line t repo
  [ -f "$SPEAK_LAST" ] || return 0
  IFS= read -r line < "$SPEAK_LAST"
  t=${line%%$'\t'*}
  repo=${line#*$'\t'}
  case $t in '' | *[!0-9]*) return 0 ;; esac
  [ "$repo" != "$1" ] && return 0
  [ $(( $(date +%s) - t )) -gt "$INTRO_GAP" ]
}

# Start the child that plays the current job. The child gets its own process group (set -m).
start_play() {
  local text intro= intro_ms=0 base wbase output player want=0 fast=0 delay=0
  text=$(jq -r '.text // ""' "$cur" 2>/dev/null)
  find_sound
  set_voice
  output=$(speak_output)
  player=$(speak_player)
  play_count=$((play_count + 1))
  base="$SPEAK_TMP/play.$$.$play_count"

  if { [ -n "$sound" ] || [ -n "$cur_repo" ]; } && intro_wanted "$cur_repo"; then
    want=1
    wbase=$(intro_base "$cur_repo" "$sound")
    if [ -f "$wbase.wav" ] && [ -f "$wbase.ms" ]; then
      intro=$wbase.wav
      read -r intro_ms < "$wbase.ms"
      touch "$intro" "$wbase.ms"
    fi
  fi
  # Record the repo now. A command or the end of the job writes the end time again.
  write_last "$cur_repo"
  printf '%s\n' "$text" > "$base.txt"
  cp -f "$base.txt" "$SPEAK_DIR/say.txt"

  set -m
  if [ "$output" = file ]; then
    # Render the intro (if necessary) and the text into one WAV file. Then run the player.
    (
      parts=()
      if [ "$want" = 1 ]; then
        if [ -z "$intro" ]; then
          build_intro "$wbase" "$cur_repo" "$sound" && intro=$wbase.wav
        fi
        [ -n "$intro" ] && parts+=("$intro")
      fi
      if say "${say_args[@]}" --file-format=WAVE --data-format="$WAV_FORMAT" -o "$base.speech.wav" \
        -f "$base.txt" && join_wav "$base.all.wav" "${parts[@]}" "$base.speech.wav" > /dev/null; then
        rm -f "$base.speech.wav"
        /bin/bash -c "$player \"\$1\"" speak-player "$base.all.wav" < /dev/null >&2 ||
          log "player failed: $player"
      else
        log "render failed"
      fi
      rm -f "$base".*
    ) &
  else
    if [ "$want" = 1 ] && [ -z "$intro" ]; then
      # The intro is not in the cache. Do not wait for a render: play only the sound now,
      # and add the repo to the text. Make the cached intro for the next time.
      fast=1
      [ -n "$cur_repo" ] && printf 'In %s.\n%s\n' "$cur_repo" "$text" > "$base.txt"
      build_intro_bg "$wbase" "$cur_repo" "$sound"
      [ -n "$sound" ] && intro=$sound
      intro_ms=0
    fi
    if [ -n "$intro" ] && [ "$fast" = 0 ]; then
      delay=$(( intro_ms + AFPLAY_LATENCY - SAY_LATENCY + MARGIN ))
      [ "$delay" -lt 0 ] && delay=0
    fi
    (
      if [ -n "$intro" ]; then afplay "$intro" & fi
      if [ "$delay" -gt 0 ]; then sleep "$(ms_to_s "$delay")"; fi
      say "${say_args[@]}" -f "$base.txt"
      wait
      rm -f "$base".*
    ) &
  fi
  play_pid=$!
  set +m

  local how=no
  if [ "$want" = 1 ]; then
    how=yes
    [ "$output" = stream ] && { [ "$fast" = 1 ] && how=fast || how=${intro_ms}ms; }
  fi
  how="$output, intro=$how"
  [ "$output" = stream ] && how="$how, delay=${delay}ms"
  [ "$output" = file ] && how="$how, player=$player"
  log "play $(basename "$cur") ($cur_src, pid=$play_pid, $how): $(printf "%s" "$text" | tr "\n" " " | cut -c1-50)"
}

# Print the history file that comes before the file NAME (or the newest one if NAME is empty).
history_before() {
  local limit=$1 f prev=
  for f in "$SPEAK_PLAYED"/*.json; do
    [ -e "$f" ] || break
    if [ -n "$limit" ] && [[ ! "$(basename "$f")" < "$limit" ]]; then break; fi
    prev=$f
  done
  printf '%s' "$prev"
}

cmd_next() {
  paused=0
  [ -n "$cur" ] || return
  drop_cur interrupted
}

cmd_back() {
  local target limit=
  [ "$cur_src" = history ] && limit=$(basename "$cur")
  target=$(history_before "$limit")
  # At the oldest item, play that item again.
  [ -z "$target" ] && [ "$cur_src" = history ] && target=$cur
  [ -n "$target" ] || { log "back: no history"; return; }
  paused=0
  drop_cur requeue
  load_cur "$target" history
}

cmd_skip() {
  paused=0
  [ -n "$cur" ] || return
  local sid=$cur_session f n=0
  drop_cur skipped
  [ -n "$sid" ] || return
  for f in "$SPEAK_QUEUE"/*.json; do
    [ -e "$f" ] || break
    if [ "$(jq -r '.session_id // ""' "$f" 2>/dev/null)" = "$sid" ]; then
      to_history "$f" skipped
      n=$((n + 1))
    fi
  done
  log "skip: session $sid, $n queued jobs skipped"
}

cmd_pause() {
  local want=$1
  case $want in
    on) [ "$paused" = 1 ] && return ;;
    off) [ "$paused" = 0 ] && return ;;
    *) if [ "$paused" = 1 ]; then want=off; else want=on; fi ;;
  esac
  if [ "$want" = on ]; then
    # SIGSTOP on say does not pause the audio, so stop the player. Resume plays the job again from the start.
    paused=1
    stop_play
  else
    paused=0
  fi
}

cmd_clear() {
  local f
  paused=0
  drop_cur interrupted
  for f in "$SPEAK_QUEUE"/*.json; do
    [ -e "$f" ] && rm -f "$f"
  done
}

process_cmds() {
  local f c arg
  for f in "$SPEAK_CMDS"/*; do
    [ -e "$f" ] || return 0
    read -r c arg < "$f"
    rm -f "$f"
    log "command: $c $arg"
    case $c in
      next) cmd_next ;;
      back) cmd_back ;;
      skip) cmd_skip ;;
      pause) cmd_pause "$arg" ;;
      clear) cmd_clear ;;
    esac
  done
}

has_files() { local f; for f in "$1"/*; do [ -e "$f" ] && return 0; done; return 1; }

on_exit() {
  stop_play
  # A queue job that did not end goes back to the queue.
  [ "$cur_src" = queue ] && [ -n "$cur" ] && mv -f "$cur" "$SPEAK_QUEUE/" 2>/dev/null
  clear_cur
  paused=0
  if [ "$(speak_lock_pid)" = "$$" ]; then
    write_state
    speak_lock_release
  fi
  log "exit"
}
trap on_exit EXIT
trap 'exit 0' TERM INT

# A worker that was killed (kill -9) can leave its player processes. Stop them.
# Version 0.5 and later: play_pgid is a process group. Stop it only if a process in the group is
# a subshell of the old worker. Older workers: play_pid (or say_pid) is say, afplay, or a subshell.
old_pgid=$(jq -r '.play_pgid // empty' "$SPEAK_STATE" 2>/dev/null)
old_play=$(jq -r '.play_pid // .say_pid // empty' "$SPEAK_STATE" 2>/dev/null)
if [ -n "$old_pgid" ] && [ "$old_pgid" != $$ ]; then
  if ps -A -o pgid=,command= 2>/dev/null | awk -v g="$old_pgid" '$1 == g' | grep -q 'speak-worker'; then
    kill -TERM -- -"$old_pgid" 2>/dev/null
  fi
elif [ -n "$old_play" ] && [ "$old_play" != $$ ] && {
  ps -p "$old_play" -o comm= 2>/dev/null | grep -Eq '(^|/)(say|afplay)$' ||
    ps -p "$old_play" -o command= 2>/dev/null | grep -q 'speak-worker'; }; then
  pkill -TERM -P "$old_play" 2>/dev/null
  kill "$old_play" 2>/dev/null
fi
rm -f "$SPEAK_TMP"/play.* "$SPEAK_TMP"/intro.*

# A job in current/ is from a worker that stopped before the job ended. Put it back in the queue.
for f in "$SPEAK_CURRENT"/*.json; do
  [ -e "$f" ] && mv -f "$f" "$SPEAK_QUEUE/"
done

log "start"
idle_since=$SECONDS
while :; do
  # Another worker took the lock (stale lock recovery). Stop and let that worker continue.
  if [ "$(speak_lock_pid)" != "$$" ]; then
    log "lost the lock"
    stop_play
    [ "$cur_src" = queue ] && [ -n "$cur" ] && mv -f "$cur" "$SPEAK_QUEUE/" 2>/dev/null
    clear_cur
    trap - EXIT
    exit 0
  fi

  process_cmds

  if [ ! -f "$SPEAK_FLAG" ]; then
    log "speech is off"
    drop_cur interrupted
    exit 0
  fi

  # Did the player end?
  if [ -n "$play_pid" ] && ! kill -0 "$play_pid" 2>/dev/null; then
    wait "$play_pid" 2>/dev/null
    play_pid=
    write_last "$cur_repo"
    drop_cur played
  fi

  if [ "$paused" = 0 ] && [ -z "$play_pid" ]; then
    [ -n "$cur" ] || pick_next
    [ -n "$cur" ] && start_play
  fi

  write_state

  if [ -n "$cur" ] || [ "$paused" = 1 ]; then
    idle_since=$SECONDS
  elif [ $(( SECONDS - idle_since )) -ge "$IDLE_LIMIT" ]; then
    # Release the lock, then look again. A job that came in before the release would otherwise wait.
    write_state
    speak_lock_release
    if { has_files "$SPEAK_QUEUE" || has_files "$SPEAK_CMDS"; } && speak_lock_acquire; then
      idle_since=$SECONDS
      continue
    fi
    log "idle exit"
    trap - EXIT
    exit 0
  fi

  sleep "$POLL"
done
