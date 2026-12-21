#!/bin/zsh
# Let Gemini (via the local `agy` CLI, the user's Gemini subscription) write code in an isolated git worktree.
# Claude reviews the diff, builds and tests it, and only then brings it into the main checkout.
# usage: tools/gemini-code.sh <round> <prompt-file>   → .collab/<round>.gemini-code.md, diff in .collab/<round>.gemini.diff
# The worktree lives at $GEMINI_WT (default /tmp/updraft-gemini-wt) on branch gemini/work; it is reset to the main
# checkout's HEAD before every round unless GEMINI_KEEP=1. One conversation is reused (.collab/gemini_code_conversation).
set -u
ROOT="${0:A:h:h}"; C="$ROOT/.collab"; mkdir -p "$C"
NAME="$1"; PROMPT_FILE="${2:A}"
WT="${GEMINI_WT:-/tmp/updraft-gemini-wt}"
CONV="$C/gemini_code_conversation"

if [[ ! -d "$WT/.git" && ! -f "$WT/.git" ]]; then
  git -C "$ROOT" worktree add -f -B gemini/work "$WT" HEAD >/dev/null || exit 2
elif [[ "${GEMINI_KEEP:-0}" != "1" ]]; then
  git -C "$WT" reset -q --hard "$(git -C "$ROOT" rev-parse HEAD)" && git -C "$WT" clean -qfd || exit 2
fi
BASE=$(git -C "$WT" rev-parse HEAD)

# Headless mode can't prompt, so file writes are allowed only inside the worktree (never the main checkout).
REAL_WT="${WT:A}"
ALLOW=""
for d in "$WT" "$REAL_WT"; do for t in write_file; do ALLOW+="\"$t($d)\","; done; done
SETTINGS="{\"permissions\":{\"allow\":[${ALLOW%,}]}}"
args=(--mode accept-edits --sandbox --model gemini-4-neon-high --settings "$SETTINGS" --output-format json --print-timeout 1800s)
[[ -s "$CONV" && "${GEMINI_NEW:-0}" != "1" ]] && args+=(--conversation "$(cat "$CONV")")
cd "$WT"
agy -p "$(cat "$PROMPT_FILE")" "${args[@]}" > "$C/$NAME.gemini-code.json" 2>"$C/$NAME.gemini-code.err"
rc=$?
python3 -I - "$C/$NAME.gemini-code.json" "$C/$NAME.gemini-code.md" "$CONV" <<'EOF'
import json, sys, os
src, out, conv = sys.argv[1:4]
try:
    d = json.load(open(src))
except Exception as e:
    print("PARSE_ERROR", e); sys.exit(3)
open(out, "w").write(d.get("response", ""))
cid = d.get("conversation_id")
if cid and not (os.path.exists(conv) and open(conv).read().strip()):
    open(conv, "w").write(cid)
u = d.get("usage", {})
print(f"status={d.get('status')} conv={cid} in={u.get('input_tokens')} out={u.get('output_tokens')}")
EOF
git -C "$WT" add -A -N . && git -C "$WT" diff "$BASE" > "$C/$NAME.gemini.diff"
echo "----- changed files -----"; git -C "$WT" diff --stat "$BASE"
echo "----- gemini reply -----"; cat "$C/$NAME.gemini-code.md"
exit $rc
