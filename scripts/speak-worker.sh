#!/bin/bash
# Speech worker: play the jobs in ~/.claude/speak/queue/ one at a time, in arrival order.
# Only one worker runs at a time (mkdir lock). The hook and speakctl start it when necessary.
#
# Control channel: speakctl writes one file for each command into cmd/.
# The worker polls cmd/ every 0.2 seconds, also while say runs, so a command takes effect quickly.
# Only the worker changes queue/, current/, and played/ (the hook only adds to queue/).
#
# Environment:
#   CLAUDE_SAY_VOICE      voice for say (optional)
#   CLAUDE_SAY_RATE       words per minute for say (optional)
#   CLAUDE_SPEAK_MAX_AGE  discard queued jobs older than this number of seconds (optional)
#   CLAUDE_SPEAK_IDLE     seconds with an empty queue before the worker exits (default 60)

here=$(cd -P "$(dirname "$0")" && pwd)
. "$here/speak-lib.sh"

POLL=0.2
IDLE_LIMIT=${CLAUDE_SPEAK_IDLE:-60}
MAX_AGE=${CLAUDE_SPEAK_MAX_AGE:-}

speak_mkdirs
speak_lock_acquire || exit 0

cur=          # path of the job that plays now (in current/ or in played/)
cur_src=      # "queue" or "history"
cur_repo=
cur_session=
say_pid=
paused=0
last_repo=    # repo of the last job that the worker played; empty, so the first job gets an announcement
announce=0    # 1 = announce the repo also if it did not change (after a resume)
state_line=

log() { printf '%s worker[%s]: %s\n' "$(date '+%F %T')" $$ "$*" >&2; }

# Write state.json atomically. Do it only when the state changes.
write_state() {
  local st=idle
  [ -n "$cur" ] && st=playing
  [ "$paused" = 1 ] && st=paused
  local line="$st|$cur|$say_pid"
  [ "$line" = "$state_line" ] && return
  state_line=$line
  jq -n --arg state "$st" --argjson pid $$ --arg say_pid "$say_pid" \
    --arg file "$cur" --arg source "$cur_src" \
    '{state: $state, worker_pid: $pid,
      say_pid: (if $say_pid == "" then null else ($say_pid | tonumber) end),
      current: (if $file == "" then null else {file: $file, source: $source} end)}' \
    > "$SPEAK_TMP/state.$$" && mv -f "$SPEAK_TMP/state.$$" "$SPEAK_STATE"
}

stop_say() {
  if [ -n "$say_pid" ]; then
    kill "$say_pid" 2>/dev/null
    wait "$say_pid" 2>/dev/null
    say_pid=
  fi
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
  stop_say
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
  say ${CLAUDE_SAY_VOICE:+-v "$CLAUDE_SAY_VOICE"} ${CLAUDE_SAY_RATE:+-r "$CLAUDE_SAY_RATE"} \
    -f "$SPEAK_DIR/say.txt" &
  say_pid=$!
  log "play $(basename "$cur") ($cur_src, say=$say_pid): $(printf "%s" "$text" | tr "\n" " " | cut -c1-50)"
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
    # SIGSTOP on say does not pause the audio, so stop say. Resume plays the job again from the start.
    paused=1
    stop_say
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
  stop_say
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

# A worker that was killed (kill -9) can leave its say process. Stop that say process.
old_say=$(jq -r '.say_pid // empty' "$SPEAK_STATE" 2>/dev/null)
if [ -n "$old_say" ] && ps -p "$old_say" -o comm= 2>/dev/null | grep -Eq '(^|/)say$'; then
  kill "$old_say" 2>/dev/null
fi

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
    stop_say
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

  # Did say end?
  if [ -n "$say_pid" ] && ! kill -0 "$say_pid" 2>/dev/null; then
    wait "$say_pid" 2>/dev/null
    say_pid=
    drop_cur played
  fi

  if [ "$paused" = 0 ] && [ -z "$say_pid" ]; then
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
