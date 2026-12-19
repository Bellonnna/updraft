#!/bin/zsh
# Send one round to the shared Codex collaboration thread.
# usage: tools/codex-ask.sh <round-name> <prompt-file>
# exit 0 = ok, 42 = usage limit hit (see .collab/<round>.limit), other = error
set -u
ROOT="${0:A:h:h}"
CODEX="/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
MODEL="${CODEX_MODEL:-gpt-6.3-astra}"
EFFORT="${CODEX_EFFORT:-high}"
ROUND="$1"; PROMPT_FILE="$2"
mkdir -p "$ROOT/.collab"
OUT="$ROOT/.collab/$ROUND.out.md"; EV="$ROOT/.collab/$ROUND.jsonl"
THREAD_FILE="$ROOT/.collab/thread_id"
cd "$ROOT"
# Weekly-quota guard: keep headroom for the user's own Codex use.
WEEKLY_MAX="${CODEX_WEEKLY_MAX:-85}"
latest=$(ls -t "$HOME"/.codex/sessions/*/*/*/rollout-*.jsonl 2>/dev/null | head -5)
weekly=$(for f in ${(f)latest}; do tail -n 300 "$f" | grep -o '"secondary":{"used_percent":[0-9.]*' | tail -1; done | grep -o '[0-9.]*$' | sort -n | tail -1)
if [[ -n "$weekly" ]] && (( ${weekly%.*} >= WEEKLY_MAX )); then
  echo "WEEKLY_GUARD: Codex weekly usage ${weekly}% >= ${WEEKLY_MAX}%, not sending."; exit 43
fi
common=(-m "$MODEL" -c "model_reasoning_effort=\"$EFFORT\"" --json -o "$OUT" --skip-git-repo-check -c sandbox_mode="workspace-write" -c approval_policy="never")
if [[ -s "$THREAD_FILE" ]]; then
  "$CODEX" exec resume "$(cat "$THREAD_FILE")" "${common[@]}" - < "$PROMPT_FILE" > "$EV" 2>"$ROOT/.collab/$ROUND.err"
  rc=$?
else
  "$CODEX" exec -C "$ROOT" "${common[@]}" - < "$PROMPT_FILE" > "$EV" 2>"$ROOT/.collab/$ROUND.err"
  rc=$?
  tid=$(grep -m1 -o '"thread_id":"[^"]*"' "$EV" | cut -d'"' -f4)
  [[ -n "$tid" ]] && echo "$tid" > "$THREAD_FILE"
fi
if grep -qiE 'usage_limit|usage limit|rate_limit_exceeded' "$EV" "$ROOT/.collab/$ROUND.err" 2>/dev/null; then
  grep -ohiE "try again at [^\".]*" "$EV" "$ROOT/.collab/$ROUND.err" | head -1 > "$ROOT/.collab/$ROUND.limit"
  echo "USAGE_LIMIT: $(cat "$ROOT/.collab/$ROUND.limit")"; exit 42
fi
echo "exit=$rc thread=$(cat "$THREAD_FILE" 2>/dev/null)"
echo "----- codex reply -----"; cat "$OUT" 2>/dev/null
exit $rc
