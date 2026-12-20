#!/bin/zsh
# Ask Gemini (via the local `agy` CLI, user's Gemini subscription) for ideas. Read-only: plan mode + sandbox.
# usage: tools/gemini-ask.sh <name> <prompt-file>   → .collab/<name>.gemini.md
# Continuity: every call resumes the same conversation (.collab/gemini_conversation). Gemini only
# gives ideas, so no cache management; a new conversation (seeded with .collab/gemini-handoff.md)
# is started only when none exists or GEMINI_NEW=1.
# Gemini is used for ideas only (it hallucinates): never let it edit the repo.
set -u
ROOT="${0:A:h:h}"; C="$ROOT/.collab"; mkdir -p "$C"
NAME="$1"; PROMPT_FILE="${2:A}"
CONV="$C/gemini_conversation"; STARTED="$C/gemini_started"
WORK="${TMPDIR:-/tmp}/updraft-gemini"; mkdir -p "$WORK"   # empty dir: it must not read or touch the repo
now=$(date +%s)
args=(--mode plan --sandbox --output-format json --print-timeout 600s)
send="$PROMPT_FILE"
if [[ -s "$CONV" && "${GEMINI_NEW:-0}" != "1" ]]; then
  args+=(--conversation "$(cat "$CONV")")
else
  [[ -s "$CONV" ]] && echo "$(cat "$CONV") $(cat "$STARTED" 2>/dev/null) retired=$now" >> "$C/gemini-conversations.log"
  : > "$CONV"
  if [[ -s "$C/gemini-handoff.md" ]]; then
    send="$C/$NAME.gemini-first.md"
    { cat "$C/gemini-handoff.md"; printf '\n\n---\n\n'; cat "$PROMPT_FILE"; } > "$send"
  fi
fi
cd "$WORK"
agy -p "$(cat "$send")" "${args[@]}" > "$C/$NAME.gemini.json" 2>"$C/$NAME.gemini.err"
rc=$?
python3 -I - "$C/$NAME.gemini.json" "$C/$NAME.gemini.md" "$CONV" "$STARTED" <<'EOF'
import json, sys, time, os
src, out, conv, started = sys.argv[1:5]
try:
    d = json.load(open(src))
except Exception as e:
    print("PARSE_ERROR", e); sys.exit(3)
open(out, "w").write(d.get("response", ""))
cid = d.get("conversation_id")
if cid and not (os.path.exists(conv) and open(conv).read().strip()):
    open(conv, "w").write(cid); open(started, "w").write(str(int(time.time())))
u = d.get("usage", {})
print(f"status={d.get('status')} conv={cid} in={u.get('input_tokens')} cache_read={u.get('cache_read_tokens')} out={u.get('output_tokens')}")
EOF
echo "----- gemini reply -----"; cat "$C/$NAME.gemini.md"
exit $rc
