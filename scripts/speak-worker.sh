#!/bin/bash
# Speech worker: play the jobs in ~/.claude/speak/queue/ one at a time, in arrival order.
# Only one worker runs at a time (mkdir lock). The hook and speakctl start it when necessary.
#
# Control channel: speakctl writes one file for each command into cmd/.
# The worker polls cmd/ every 0.2 seconds, also while a job plays, so a command takes effect quickly.
#
# Start sound: if a sound is set, the worker plays it before each job.
# To prevent a gap between the sound and the speech, one child process does these steps:
#   1. say renders the text to a WAV file (say -o).
#   2. afconvert changes the sound to the same WAV format.
#   3. join_wav puts the sound and the speech into one WAV file.
#   4. afplay plays that file (exec, so the PID of the child does not change).
# Without a sound, the child is say, as before. The worker keeps the PID of the child in play_pid.
# Only the worker changes queue/, current/, and played/ (the hook only adds to queue/).
#
# Environment:
#   CLAUDE_SAY_VOICE      voice for say (optional)
#   CLAUDE_SAY_RATE       words per minute for say (optional)
#   CLAUDE_SPEAK_MAX_AGE  discard queued jobs older than this number of seconds (optional)
#   CLAUDE_SPEAK_IDLE     seconds with an empty queue before the worker exits (default 60)
#   CLAUDE_SPEAK_SOUND    audio file to play before each job (optional). If it is not set,
#                         the worker reads the path from the file sound in the speak directory.
#                         If that file does not exist, the worker uses the bundled sounds/chirp.wav.
#                         An empty value turns the sound off.

here=$(cd -P "$(dirname "$0")" && pwd)
. "$here/speak-lib.sh"

# The default start sound, bundled with the plugin (<plugin root>/sounds/chirp.wav).
DEFAULT_SOUND=$(cd -P "$here/.." && pwd)/sounds/chirp.wav

POLL=0.2
IDLE_LIMIT=${CLAUDE_SPEAK_IDLE:-60}
MAX_AGE=${CLAUDE_SPEAK_MAX_AGE:-}

speak_mkdirs
speak_lock_acquire || exit 0

cur=          # path of the job that plays now (in current/ or in played/)
cur_src=      # "queue" or "history"
cur_repo=
cur_session=
play_pid=     # PID of the child that plays the current job (say, or the render-and-afplay process)
paused=0
last_repo=    # repo of the last job that the worker played; empty, so the first job gets an announcement
announce=0    # 1 = announce the repo also if it did not change (after a resume)
state_line=
sound_warned= # the missing sound file that the log already shows
play_count=0  # number of jobs that this worker started; gives each job its own temporary file names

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
      current: (if $file == "" then null else {file: $file, source: $source} end)}' \
    > "$SPEAK_TMP/state.$$" && mv -f "$SPEAK_TMP/state.$$" "$SPEAK_STATE"
}

# Stop the child that plays (say, say -o, or afplay), and delete its temporary audio files.
stop_play() {
  if [ -n "$play_pid" ]; then
    kill "$play_pid" 2>/dev/null
    wait "$play_pid" 2>/dev/null
    play_pid=
  fi
  rm -f "$SPEAK_TMP/play.$$".*.wav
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
  ' "$@"
}

start_say() {
  local text
  text=$(jq -r '.text // ""' "$cur" 2>/dev/null)
  if [ -n "$cur_repo" ] && { [ "$cur_repo" != "$last_repo" ] || [ "$announce" = 1 ]; }; then
    text="In $cur_repo.
$text"
  fi
  last_repo=$cur_repo
  announce=0
  printf '%s\n' "$text" > "$SPEAK_DIR/say.txt"
  local sound base
  play_count=$((play_count + 1))
  base="$SPEAK_TMP/play.$$.$play_count"
  find_sound
  if [ -z "$sound" ]; then
    say ${CLAUDE_SAY_VOICE:+-v "$CLAUDE_SAY_VOICE"} ${CLAUDE_SAY_RATE:+-r "$CLAUDE_SAY_RATE"} \
      -f "$SPEAK_DIR/say.txt" &
    play_pid=$!
  else
    # The child renders first, then plays the sound and the speech as one file. Thus no gap occurs.
    # On TERM, the child stops the say -o process and exits. After exec, TERM stops afplay.
    (
      trap 'kill $c 2>/dev/null; wait $c 2>/dev/null; exit 1' TERM
      say ${CLAUDE_SAY_VOICE:+-v "$CLAUDE_SAY_VOICE"} ${CLAUDE_SAY_RATE:+-r "$CLAUDE_SAY_RATE"} \
        -f "$SPEAK_DIR/say.txt" --file-format=WAVE --data-format=LEI16@44100 -o "$base.speech.wav" &
      c=$!
      if wait $c && afconvert -f WAVE -d LEI16@44100 -c 1 "$sound" "$base.sound.wav" &&
        join_wav "$base.all.wav" "$base.sound.wav" "$base.speech.wav"; then
        exec afplay "$base.all.wav"
      fi
      log "render failed; speak without the sound"
      exec say ${CLAUDE_SAY_VOICE:+-v "$CLAUDE_SAY_VOICE"} ${CLAUDE_SAY_RATE:+-r "$CLAUDE_SAY_RATE"} \
        -f "$SPEAK_DIR/say.txt"
    ) &
    play_pid=$!
  fi
  log "play $(basename "$cur") ($cur_src, pid=$play_pid${sound:+, sound}): $(printf "%s" "$text" | tr "\n" " " | cut -c1-50)"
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
  announce=1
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
    announce=1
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

# A worker that was killed (kill -9) can leave its player process. Stop that process.
# The player is say, afplay, or a subshell of the old worker (while say -o renders).
# Older workers wrote say_pid.
old_play=$(jq -r '.play_pid // .say_pid // empty' "$SPEAK_STATE" 2>/dev/null)
if [ -n "$old_play" ] && [ "$old_play" != $$ ] && {
  ps -p "$old_play" -o comm= 2>/dev/null | grep -Eq '(^|/)(say|afplay)$' ||
    ps -p "$old_play" -o command= 2>/dev/null | grep -q 'speak-worker'; }; then
  pkill -TERM -P "$old_play" 2>/dev/null
  kill "$old_play" 2>/dev/null
fi
rm -f "$SPEAK_TMP"/play.*.wav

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
    drop_cur played
  fi

  if [ "$paused" = 0 ] && [ -z "$play_pid" ]; then
    [ -n "$cur" ] || pick_next
    [ -n "$cur" ] && start_say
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
