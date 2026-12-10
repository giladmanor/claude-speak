#!/bin/bash
# Claude Code Stop hook: put Claude's last reply in the speech queue.
# The hook does not speak. The worker (speak-worker.sh) plays the queue, one job at a time.
# The hook does something only while ~/.claude/speak-on exists (toggle with: touch / rm).

here=$(cd -P "$(dirname "$0")" && pwd)
. "$here/speak-lib.sh"

[ -f "$SPEAK_FLAG" ] || exit 0

input=$(cat)
msg=$(printf '%s' "$input" | jq -r '.last_assistant_message // empty')
[ -n "$msg" ] || exit 0

# Remove code blocks and markdown symbols, so that the text reads naturally.
text=$(printf '%s\n' "$msg" | sed -E \
  -e '/^```/,/^```/d' \
  -e 's/\[([^]]*)\]\([^)]*\)/\1/g' \
  -e 's/[`*#>_|]//g')
# Do not queue a reply that has only code or white space.
[ -n "$(printf '%s' "$text" | tr -d '[:space:]')" ] || exit 0

session_id=$(printf '%s' "$input" | jq -r '.session_id // empty')
cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
repo=
if [ -n "$cwd" ]; then
  top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)
  repo=$(basename "${top:-$cwd}")
fi

speak_mkdirs
stamp=$(speak_stamp)
name="$stamp-$$.json"

# Write the job to tmp/, then move it into queue/. The mv is atomic, so the worker never sees half a file.
jq -n --argjson time "$stamp" --arg session_id "$session_id" --arg repo "$repo" --arg text "$text" \
  '{time: $time, session_id: $session_id, repo: $repo, text: $text}' > "$SPEAK_TMP/$name" &&
  mv "$SPEAK_TMP/$name" "$SPEAK_QUEUE/$name" || exit 1

# Keep a stable path to the control CLI for the skill and for permission rules.
ln -sfn "$here/speakctl" "$SPEAK_DIR/speakctl" 2>/dev/null

speak_ensure_worker
exit 0
