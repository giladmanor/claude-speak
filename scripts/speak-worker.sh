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
# Pause and resume: say cannot pause, so pause stops the play and records the position.
# In stream mode, say runs with --interactive. say then writes each word to its output when it
# speaks that word. The worker reads the last word from that output (say_pos). In file mode, the
# worker estimates the position from the time that the player played (file_pos).
# The worker keeps the resume point in the job file (.resume, a byte offset in .text). The resume
# point is the start of the sentence before the sentence that played at the pause.
# A resume plays the text from that point. Each other start plays the text from the start.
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
play_base=    # the path (without the extension) of the temporary files of the play that runs now
play_from=0   # the byte offset in the job text where the play that runs now starts
play_prefix=0 # the bytes before the job text in the say text file ("In <repo>.\n" in the fast path)
play_output=  # the output mode of the play that runs now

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
  play_base=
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
  jq --arg r "$result" '.result = $r | .ended = now | del(.resume)' "$f" > "$SPEAK_TMP/$name.h" 2>/dev/null &&
    mv -f "$SPEAK_TMP/$name.h" "$SPEAK_PLAYED/$name" && rm -f "$f"
  trim_history
}

clear_cur() { cur= cur_src= cur_repo= cur_session=; }

# Set the resume point of the job file FILE to OFFSET (bytes). An empty OFFSET removes it.
# Write the file only when the value changes.
set_resume() {
  local f=$1 r=$2 old
  [ -f "$f" ] || return 0
  old=$(jq -r '.resume // ""' "$f" 2>/dev/null)
  [ "$old" = "$r" ] && return 0
  if [ -n "$r" ]; then
    jq --argjson r "$r" '.resume = $r' "$f" > "$SPEAK_TMP/resume.$$" 2>/dev/null
  else
    jq 'del(.resume)' "$f" > "$SPEAK_TMP/resume.$$" 2>/dev/null
  fi && mv -f "$SPEAK_TMP/resume.$$" "$f"
  rm -f "$SPEAK_TMP/resume.$$"
}

# Print the resume point of the job file FILE: a byte offset in .text, or 0.
get_resume() {
  local r
  r=$(jq -r '.resume // 0' "$1" 2>/dev/null)
  case $r in '' | *[!0-9]*) r=0 ;; esac
  printf '%s\n' "$r"
}

# Stop the current job. A queue job goes to history with RESULT, or back to the queue if RESULT is "requeue".
drop_cur() {
  local result=$1
  stop_play
  [ -n "$cur" ] || return
  if [ "$cur_src" = queue ]; then
    if [ "$result" = requeue ]; then
      set_resume "$cur" ""
      mv -f "$cur" "$SPEAK_QUEUE/" 2>/dev/null
    else
      to_history "$cur" "$result"
    fi
  else
    # A history job keeps no resume point after it stops.
    set_resume "$cur" ""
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

# Print the byte offset in the say text file TXT of the last word that say spoke, or nothing.
# OUT is the output of say --interactive=bold (TERM=xterm-256color). For each word, say writes
# "\r\e[M" and the line, with the word between "\e[1m" and "\e(B\e[m". After the last word of a
# line, say writes "\n" (also for an empty line). The first word of a new line has no "\r\e[M".
say_pos() {
  perl -e '
    my ($out, $txt) = @ARGV;
    open(my $t, "<:raw", $txt) or exit 0;
    my @start = (0);
    my $n = 0;
    while (my $l = <$t>) { $n += length $l; push @start, $n }
    close $t;
    open(my $o, "<:raw", $out) or exit 0;
    my $d = do { local $/; <$o> };
    close $o;
    my ($line, $cur, $pos) = (0, 0, undef);
    while ($d =~ /\G(?:(\e\[1m)|(\e\[[0-9;?]*[A-Za-z]|\e\([A-Za-z0-9])|(\r)|(\n)|([^\e\r\n]+)|(\e))/gc) {
      if (defined $1) { $pos = ($start[$line] // $n) + $cur }
      elsif (defined $3) { $cur = 0 }
      elsif (defined $4) { $line++; $cur = 0 }
      elsif (defined $5) { $cur += length $5 }
    }
    print "$pos\n" if defined $pos;
  ' "$1" "$2"
}

# Print the start of the sentence before the sentence that has the byte offset POS: sentence_before POS.
# The text comes on stdin. A sentence ends at ".", "!", or "?" (and closing quotes or brackets)
# before white space, or at a line end. If POS is in the first or second sentence, print 0.
sentence_before() {
  perl -e '
    my $pos = $ARGV[0];
    my $d = do { local $/; <STDIN> } // "";
    my @starts = (0);
    while ($d =~ /(?:[.!?]["\x27)\]]*\s+|[ \t]*\n\s*)/g) {
      my $e = pos($d);
      push @starts, $e if $e < length($d) && $e > $starts[-1];
    }
    my $k = 0;
    for my $i (0 .. $#starts) { $k = $i if $starts[$i] <= $pos }
    print $k >= 1 ? $starts[$k - 1] : 0, "\n";
  ' "$1"
}

# Print the time in milliseconds since 1970.
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }

# Print the byte offset in the job text that the play that runs now has reached, or nothing
# if no word of the job text played yet.
play_pos() {
  local b=$play_base off= t0 ms intro_ms speech_ms len elapsed
  [ -n "$b" ] || return 0
  if [ "$play_output" = file ]; then
    # The player started at the time in $b.pstart. The file $b.meta has the length of the intro,
    # the length of the speech (milliseconds), and the length of the text (bytes).
    [ -f "$b.pstart" ] && [ -f "$b.meta" ] || return 0
    read -r t0 < "$b.pstart"
    read -r intro_ms speech_ms len < "$b.meta"
    ms=$(now_ms)
    elapsed=$(( ms - t0 - AFPLAY_LATENCY - intro_ms ))
    [ "$elapsed" -gt 0 ] && [ "${speech_ms:-0}" -gt 0 ] || return 0
    [ "$elapsed" -gt "$speech_ms" ] && elapsed=$speech_ms
    off=$(( elapsed * len / speech_ms ))
  else
    [ -f "$b.say.out" ] || return 0
    off=$(say_pos "$b.say.out" "$b.txt")
    [ -n "$off" ] || return 0
    off=$(( off - play_prefix ))
    # A word of "In <repo>." in the fast path is not a word of the job text.
    [ "$off" -ge 0 ] || return 0
  fi
  printf '%s\n' $(( play_from + off ))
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
  local text intro= intro_ms=0 base wbase output player want=0 fast=0 delay=0 from
  text=$(jq -r '.text // ""' "$cur" 2>/dev/null)
  # After a pause, play from the resume point. LC_ALL=C: the offsets are bytes.
  from=$(get_resume "$cur")
  [ "$from" -lt "${#text}" ] || from=0
  text=${text:$from}
  find_sound
  set_voice
  output=$(speak_output)
  player=$(speak_player)
  play_count=$((play_count + 1))
  base="$SPEAK_TMP/play.$$.$play_count"
  play_base=$base play_from=$from play_prefix=0 play_output=$output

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
        -f "$base.txt" && all_ms=$(join_wav "$base.all.wav" "${parts[@]}" "$base.speech.wav"); then
        rm -f "$base.speech.wav"
        # Record the lengths and the start time of the player for play_pos.
        part_ms=0
        [ ${#parts[@]} -gt 0 ] && read -r part_ms < "$wbase.ms"
        echo "${part_ms:-0} $(( all_ms - ${part_ms:-0} )) ${#text}" > "$base.meta"
        now_ms > "$base.pstart"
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
      if [ -n "$cur_repo" ]; then
        printf 'In %s.\n%s\n' "$cur_repo" "$text" > "$base.txt"
        play_prefix=$(( ${#cur_repo} + 5 ))
      fi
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
      # --interactive writes each word when say speaks it. play_pos reads the output.
      TERM=xterm-256color say "${say_args[@]}" --interactive=bold -f "$base.txt" > "$base.say.out"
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
  [ "$from" -gt 0 ] && how="$how, from=$from"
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
  # A replay from the history plays from the start.
  set_resume "$target" ""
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
    # SIGSTOP on say does not pause the audio, so stop the player. Before that, record the resume
    # point in the job file: the start of the sentence before the sentence that played.
    # If no word of the job text played in this play, keep the resume point as it is.
    paused=1
    if [ -n "$cur" ] && [ -n "$play_pid" ]; then
      local pos resume
      pos=$(play_pos)
      if [ -n "$pos" ]; then
        resume=$(jq -j '.text // ""' "$cur" 2>/dev/null | sentence_before "$pos")
        [ -n "$resume" ] && set_resume "$cur" "$resume"
        log "pause: position $pos, resume at $resume"
      fi
    fi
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
