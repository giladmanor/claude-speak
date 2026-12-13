# Shared paths and functions for speak.sh, speak-worker.sh, and speakctl.
# Source this file. Do not run it.

export LC_ALL=C

SPEAK_DIR=${CLAUDE_SPEAK_DIR:-$HOME/.claude/speak}
SPEAK_FLAG=${CLAUDE_SPEAK_FLAG:-$HOME/.claude/speak-on}

SPEAK_QUEUE=$SPEAK_DIR/queue      # jobs that wait, one JSON file for each reply
SPEAK_TMP=$SPEAK_DIR/tmp          # files are written here first, then moved
SPEAK_PLAYED=$SPEAK_DIR/played    # history, a maximum of SPEAK_HISTORY_MAX items
SPEAK_CURRENT=$SPEAK_DIR/current  # the queue job that the worker plays now
SPEAK_CMDS=$SPEAK_DIR/cmd         # control commands from speakctl
SPEAK_LOCK=$SPEAK_DIR/worker.lock # mkdir lock; the file "pid" in it has the worker PID
SPEAK_STATE=$SPEAK_DIR/state.json # state that the worker writes for speakctl status
SPEAK_LOG=$SPEAK_DIR/worker.log
SPEAK_CACHE=$SPEAK_DIR/cache      # cached intro files (start sound + "In <repo>.")
SPEAK_LAST=$SPEAK_DIR/last        # end time and repo of the last speech, for the intro rule
SPEAK_HISTORY_MAX=50

# Print the output mode: "stream" or "file". The file output wins over CLAUDE_SPEAK_OUTPUT.
# Thus speakctl output changes the mode also for a worker that has a different environment.
speak_output() {
  local v=${CLAUDE_SPEAK_OUTPUT:-}
  [ -f "$SPEAK_DIR/output" ] && read -r v < "$SPEAK_DIR/output"
  case $v in file) echo file ;; *) echo stream ;; esac
}

# Print the player command for file output. The file player wins over CLAUDE_SPEAK_PLAYER.
speak_player() {
  local v=${CLAUDE_SPEAK_PLAYER:-}
  [ -f "$SPEAK_DIR/player" ] && read -r v < "$SPEAK_DIR/player"
  printf '%s\n' "${v:-afplay}"
}

# Find the directory of the scripts. Follow symlinks (speakctl can be a symlink).
speak_script_dir() {
  local src=$1 dir
  while [ -L "$src" ]; do
    dir=$(cd -P "$(dirname "$src")" && pwd)
    src=$(readlink "$src")
    case $src in /*) ;; *) src=$dir/$src ;; esac
  done
  cd -P "$(dirname "$src")" && pwd
}

speak_mkdirs() {
  mkdir -p "$SPEAK_QUEUE" "$SPEAK_TMP" "$SPEAK_PLAYED" "$SPEAK_CURRENT" "$SPEAK_CMDS"
}

# Print a sortable time stamp: 10 digits of seconds, a dot, and 6 digits of microseconds.
# If perl is not available, use the seconds and the PID (the order in one second is then not exact).
speak_stamp() {
  perl -MTime::HiRes=time -e 'printf "%017.6f", time' 2>/dev/null ||
    printf '%010d.%06d' "$(date +%s)" $(($$ % 1000000))
}

# Print the PID in the lock, or nothing.
speak_lock_pid() {
  local p=
  [ -f "$SPEAK_LOCK/pid" ] && read -r p < "$SPEAK_LOCK/pid" 2>/dev/null
  printf '%s' "$p"
}

# Return 0 if the process PID is alive and is a speak worker.
speak_pid_is_worker() {
  [ -n "$1" ] && kill -0 "$1" 2>/dev/null &&
    ps -p "$1" -o command= 2>/dev/null | grep -q 'speak-worker'
}

speak_worker_alive() {
  speak_pid_is_worker "$(speak_lock_pid)"
}

# Take the worker lock for this process ($$). Return 1 if a live worker has the lock.
# A lock is stale when its PID is dead, or when it has no PID file after 5 seconds.
speak_lock_acquire() {
  local try mtime
  for try in 1 2 3; do
    if mkdir "$SPEAK_LOCK" 2>/dev/null; then
      echo $$ > "$SPEAK_LOCK/pid.$$" && mv -f "$SPEAK_LOCK/pid.$$" "$SPEAK_LOCK/pid"
      return 0
    fi
    speak_worker_alive && return 1
    if [ ! -f "$SPEAK_LOCK/pid" ]; then
      mtime=$(stat -f %m "$SPEAK_LOCK" 2>/dev/null) || continue
      if [ $(( $(date +%s) - mtime )) -lt 5 ]; then
        sleep 0.3
        continue
      fi
    fi
    # The lock is stale. Move it away with one atomic mv, then remove it.
    mv "$SPEAK_LOCK" "$SPEAK_LOCK.stale.$$" 2>/dev/null && rm -rf "$SPEAK_LOCK.stale.$$"
  done
  return 1
}

# Remove the lock only if this process has it.
speak_lock_release() {
  [ "$(speak_lock_pid)" = "$$" ] && rm -rf "$SPEAK_LOCK"
}

# Start the worker in the background if no worker runs.
# The worker gets its own process group (set -m), so the end of the session does not stop it.
speak_ensure_worker() {
  speak_worker_alive && return 0
  local worker
  worker="$(speak_script_dir "${BASH_SOURCE[0]}")/speak-worker.sh"
  (
    set -m
    nohup "$worker" < /dev/null > /dev/null 2>> "$SPEAK_LOG" &
  )
}
