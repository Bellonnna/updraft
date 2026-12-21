#!/bin/zsh
# Send one round to the shared Codex collaboration thread.
# usage: tools/codex-ask.sh [--wait-on-limit] <round-name> <prompt-file>
# exit 0 = ok, 42 = usage limit hit (see .collab/<round>.limit), 43 = weekly guard,
#      44 = new thread needed but .collab/handoff.md is missing, other = error
#
# KV-cache rules (why this script is strict):
#  - One long-lived thread, resumed every round: the provider can reuse the cached prefix.
#  - Model / effort / sandbox are pinned per thread (.collab/thread_config). Changing them
#    mid-thread invalidates the cache, so we refuse unless CODEX_ALLOW_CONFIG_CHANGE=1.
#  - Prompts are short deltas that point at files by path; never paste big files.
#  - If the thread has been IDLE (no message sent) for more than CODEX_THREAD_MAX_HOURS (default 24),
#    its cache has expired and re-reading the long history is expensive, so we start a NEW thread
#    whose first message is .collab/handoff.md + the round. An active thread is kept however old it is.
set -u
ROOT="${0:A:h:h}"
CODEX="/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
MODEL="${CODEX_MODEL:-gpt-6.3-astra}"
EFFORT="${CODEX_EFFORT:-high}"
MAX_HOURS="${CODEX_THREAD_MAX_HOURS:-24}"
WAIT_ON_LIMIT=0
if [[ "${1:-}" == "--wait-on-limit" ]]; then WAIT_ON_LIMIT=1; shift; fi
ROUND="$1"; PROMPT_FILE="$2"
C="$ROOT/.collab"; mkdir -p "$C"
OUT="$C/$ROUND.out.md"; EV="$C/$ROUND.jsonl"; ERR="$C/$ROUND.err"
THREAD_FILE="$C/thread_id"; STARTED_FILE="$C/thread_started"; CONFIG_FILE="$C/thread_config"
LAST_FILE="$C/thread_last_sent"
cd "$ROOT"

rollouts() { ls -t "$HOME"/.codex/sessions/*/*/*/rollout-*.jsonl 2>/dev/null | head -5 }

# The most recent reading (newest rollout that has one). Not the max over several files: after a reset
# (e.g. a reset card) older rollouts still show the pre-reset usage.
weekly_used() {
  local f v
  for f in ${(f)"$(rollouts)"}; do
    local rec r
    rec=$(tail -n 300 "$f" | grep -o '"secondary":{"used_percent":[0-9.]*,"window_minutes":[0-9]*,"resets_at":[0-9]*' | tail -1)
    [[ -z "$rec" ]] && rec=$(tail -n 300 "$f" | grep -o '"secondary":{"used_percent":[0-9.]*' | tail -1)
    [[ -z "$rec" ]] && continue
    v=$(echo "$rec" | grep -o '"used_percent":[0-9.]*' | grep -o '[0-9.]*$')
    r=$(echo "$rec" | grep -o '"resets_at":[0-9]*' | grep -o '[0-9]*$')
    # The window has reset since this reading (naturally or by a reset card): it says nothing about now.
    [[ -n "$r" ]] && (( r < $(date +%s) )) && v=0
    echo "$v"; return
  done
}

# Latest reset epoch of any exhausted window (primary or secondary), from rollout rate_limits.
reset_epoch() {
  local f; f=$(rollouts | head -1)
  tail -n 400 "$f" | grep -o '"\(primary\|secondary\)":{"used_percent":[0-9.]*,"window_minutes":[0-9]*,"resets_at":[0-9]*' \
    | awk -F'[:,]' '{u=$3; r=$NF; if (u>=99.5 && r>m) m=r} END {print m+0}'
}

WEEKLY_MAX="${CODEX_WEEKLY_MAX:-85}"
weekly=$(weekly_used)
if [[ -n "$weekly" ]] && (( ${weekly%.*} >= WEEKLY_MAX )); then
  echo "WEEKLY_GUARD: Codex weekly usage ${weekly}% >= ${WEEKLY_MAX}%, not sending."; exit 43
fi

# --- thread lifecycle -------------------------------------------------------
fingerprint="$MODEL|$EFFORT|workspace-write|never"
now=$(date +%s)
if [[ -s "$THREAD_FILE" && ! -s "$STARTED_FILE" ]]; then
  # Backfill the start time from the thread's rollout file (first record timestamp).
  rf=$(ls "$HOME"/.codex/sessions/*/*/*/rollout-*"$(cat "$THREAD_FILE")".jsonl 2>/dev/null | head -1)
  ts=$( [[ -n "$rf" ]] && head -c 400 "$rf" | grep -o '"timestamp":"[^"]*"' | head -1 | cut -d'"' -f4 )
  [[ -n "$ts" ]] && date -j -u -f "%Y-%m-%dT%H:%M:%S" "${ts%%.*}" +%s > "$STARTED_FILE" 2>/dev/null
fi
[[ -s "$THREAD_FILE" && ! -s "$CONFIG_FILE" ]] && echo "$fingerprint" > "$CONFIG_FILE"
if [[ -s "$THREAD_FILE" && ! -s "$LAST_FILE" ]]; then
  # Backfill "last sent" from the newest round we sent on this thread.
  last=$(ls -t "$C"/*.jsonl 2>/dev/null | head -1)
  [[ -n "$last" ]] && stat -f %m "$last" > "$LAST_FILE"
fi

new_thread=0
if [[ ! -s "$THREAD_FILE" ]]; then
  new_thread=1
elif [[ -s "$LAST_FILE" ]] && (( now - $(cat "$LAST_FILE") > MAX_HOURS * 3600 )); then
  echo "THREAD_IDLE: no message to thread $(cat "$THREAD_FILE") for over ${MAX_HOURS}h; starting a NEW thread seeded with .collab/handoff.md."
  new_thread=1
elif [[ "$(cat "$CONFIG_FILE")" != "$fingerprint" && "${CODEX_ALLOW_CONFIG_CHANGE:-0}" != "1" ]]; then
  echo "CONFIG_CHANGED: thread was $(cat "$CONFIG_FILE"), now $fingerprint. This breaks the KV cache;"
  echo "set CODEX_ALLOW_CONFIG_CHANGE=1 to proceed or CODEX_THREAD_MAX_HOURS=0 to start a new thread."; exit 2
fi

SEND_FILE="$PROMPT_FILE"
if (( new_thread )) && [[ -s "$THREAD_FILE" ]]; then
  [[ -s "$C/handoff.md" ]] || { echo "HANDOFF_MISSING: write .collab/handoff.md first."; exit 44; }
  echo "$(cat "$THREAD_FILE") $(cat "$STARTED_FILE" 2>/dev/null) retired=$now" >> "$C/threads.log"
  SEND_FILE="$C/$ROUND.firstmsg.md"
  { cat "$C/handoff.md"; printf '\n\n---\n\n# 本轮任务\n\n'; cat "$PROMPT_FILE"; } > "$SEND_FILE"
  : > "$THREAD_FILE"
fi

common=(-m "$MODEL" -c "model_reasoning_effort=\"$EFFORT\"" --json -o "$OUT" --skip-git-repo-check
        -c sandbox_mode="workspace-write" -c approval_policy="never")

run_once() {
  date +%s > "$LAST_FILE"
  if [[ -s "$THREAD_FILE" ]]; then
    "$CODEX" exec resume "$(cat "$THREAD_FILE")" "${common[@]}" - < "$SEND_FILE" > "$EV" 2>"$ERR"
    rc=$?
  else
    "$CODEX" exec -C "$ROOT" "${common[@]}" - < "$SEND_FILE" > "$EV" 2>"$ERR"
    rc=$?
    tid=$(grep -m1 -o '"thread_id":"[^"]*"' "$EV" | cut -d'"' -f4)
    if [[ -n "$tid" ]]; then
      echo "$tid" > "$THREAD_FILE"; date +%s > "$STARTED_FILE"; echo "$fingerprint" > "$CONFIG_FILE"
    fi
  fi
}

# Only Codex's own error/turn.failed events (or stderr) count. Tool output inside the transcript can contain the
# same words (e.g. Codex reading this very script) and must not be mistaken for a limit.
limited() {
  grep -E '"type":"(error|turn\.failed)"' "$EV" 2>/dev/null | grep -qiE 'usage_limit|usage limit|rate_limit_exceeded' && return 0
  grep -qiE 'usage_limit|usage limit|rate_limit_exceeded' "$ERR" 2>/dev/null
}

run_once
if limited && (( WAIT_ON_LIMIT )); then
  r=$(reset_epoch); (( r > 0 )) || r=$(( $(date +%s) + 3600 ))
  wait_s=$(( r - $(date +%s) + 120 )); (( wait_s < 60 )) && wait_s=60
  echo "USAGE_LIMIT: sleeping ${wait_s}s until $(date -r $(( r + 120 )) '+%m-%d %H:%M') then retrying once."
  caffeinate -i -t "$wait_s" & sleep "$wait_s"
  run_once
fi
if limited; then
  grep -ohiE "try again at [^\".]*" "$EV" "$ERR" | head -1 > "$C/$ROUND.limit"
  r=$(reset_epoch); (( r > 0 )) && echo "resets_at=$r ($(date -r "$r" '+%m-%d %H:%M'))" >> "$C/$ROUND.limit"
  echo "USAGE_LIMIT: $(cat "$C/$ROUND.limit")"; exit 42
fi
echo "exit=$rc thread=$(cat "$THREAD_FILE" 2>/dev/null)"
echo "----- codex reply -----"; cat "$OUT" 2>/dev/null
exit $rc
