#!/bin/zsh
# Find or create a local self-signed code-signing identity ("Updraft Local Signing").
# Why: macOS binds TCC grants (Screen Recording, Accessibility, Microphone) to the code
# signature; ad-hoc builds break grants on every update. This is NOT an Apple Developer ID,
# and builds signed with it are meant to run only on this Mac.
# Output (stdout): line 1 = SHA-1, line 2 = "default" or dedicated keychain path.
# Removal:
#   security delete-keychain ~/Library/Keychains/updraft-signing.keychain-db
#   rm -f ~/Library/Application\ Support/Updraft/signing-keychain.pass

set -eu

CERT_NAME="Updraft Local Signing"
KC="${UPDRAFT_SIGNING_KEYCHAIN:-$HOME/Library/Keychains/updraft-signing.keychain-db}"
PASSFILE="${UPDRAFT_SIGNING_PASSFILE:-$HOME/Library/Application Support/Updraft/signing-keychain.pass}"
OPENSSL="/usr/bin/openssl"

find_id() {
  local out
  if (( $# > 0 )); then
    out=$(security find-identity -p codesigning "$1" 2>/dev/null || true)
  else
    out=$(security find-identity -p codesigning 2>/dev/null || true)
  fi
  print -r -- "$out" | awk -v name="$CERT_NAME" '
    $1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[0-9A-Fa-f]+$/ {
      line = $0
      if (sub(/^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-Fa-f]+[[:space:]]+"/, "", line) == 1 && index(line, name "\"") == 1) {
        rest = substr(line, length(name) + 2)
        if (rest == "" || substr(rest, 1, 1) == " ") { print $2; exit }
      }
    }
  '
}

# 1. Reuse existing identity in the user's keychain search list without changing anything.
ID=$(find_id)
if [[ -n "$ID" ]]; then
  print -r -- "$ID"
  print -r -- "default"
  exit 0
fi

# 2. Reuse dedicated keychain (unlock first, as it may lock after reboot).
case "${KC:t}" in
  login.keychain|login.keychain-db|System.keychain)
    print -u2 -- "拒绝将登录或系统钥匙串用作专用签名钥匙串：$KC"
    exit 1
    ;;
esac

EXISTING_KC=""
if [[ -e "$KC" ]]; then
  EXISTING_KC="$KC"
elif [[ -e "${KC}-db" ]]; then
  EXISTING_KC="${KC}-db"
fi

if [[ -n "$EXISTING_KC" ]]; then
  if [[ ! -f "$PASSFILE" ]]; then
    print -u2 -- "未找到签名钥匙串密码文件：$PASSFILE"
    print -u2 -- "请删除旧钥匙串后重试：security delete-keychain \"$EXISTING_KC\""
    exit 1
  fi
  PW=$(<"$PASSFILE")
  if [[ -z "$PW" ]] || ! security unlock-keychain -p "$PW" "$EXISTING_KC" >/dev/null 2>&1; then
    print -u2 -- "无法解锁签名钥匙串：$EXISTING_KC"
    print -u2 -- "请删除旧钥匙串后重试：security delete-keychain \"$EXISTING_KC\""
    exit 1
  fi
  ID=$(find_id "$EXISTING_KC")
  if [[ -n "$ID" ]]; then
    print -r -- "$ID"
    print -r -- "$EXISTING_KC"
    exit 0
  fi
  print -u2 -- "钥匙串存在但未找到「$CERT_NAME」身份：$EXISTING_KC"
  print -u2 -- "请删除旧钥匙串后重试：security delete-keychain \"$EXISTING_KC\""
  exit 1
fi

# 3. Create dedicated keychain and self-signed code-signing identity.
if [[ -e "$KC" || -e "${KC}-db" ]]; then
  print -u2 -- "目标钥匙串已存在，拒绝覆盖创建：$KC"
  exit 1
fi

print -u2 -- "首次签名：正在创建本机签名身份（$CERT_NAME）…"

TMPDIR_WORK=$(mktemp -d)
CREATED_KC_PATH=""
# create-keychain adds the new keychain to the user's search list; put the old list back so nothing else
# (Safari, Mail, other signing tools) ever sees it. Callers pass --keychain to codesign instead.
SEARCH_LIST=("${(@f)$(security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')}")
restore_search_list() { security list-keychains -d user -s "${SEARCH_LIST[@]}" >/dev/null 2>&1 || true; }
cleanup() {
  rm -rf "$TMPDIR_WORK"
  if [[ -n "$CREATED_KC_PATH" ]]; then
    security delete-keychain "$CREATED_KC_PATH" >/dev/null 2>&1 || true
    rm -f "$PASSFILE"
  fi
  restore_search_list
}
trap cleanup EXIT

mkdir -p "${PASSFILE:h}" "${KC:h}"
PW=$("$OPENSSL" rand -base64 32)

security create-keychain -p "$PW" "$KC" >/dev/null
if [[ -e "$KC" ]]; then
  CREATED_KC_PATH="$KC"
elif [[ -e "${KC}-db" ]]; then
  CREATED_KC_PATH="${KC}-db"
else
  CREATED_KC_PATH="$KC"
fi
KC="$CREATED_KC_PATH"
( umask 077; rm -f "$PASSFILE"; print -r -- "$PW" > "$PASSFILE" )

security set-keychain-settings "$KC" >/dev/null
security unlock-keychain -p "$PW" "$KC" >/dev/null

cat > "$TMPDIR_WORK/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_codesign
prompt = no
[dn]
CN = $CERT_NAME
[v3_codesign]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -sha256 \
  -keyout "$TMPDIR_WORK/key.pem" -out "$TMPDIR_WORK/cert.pem" -days 3650 \
  -subj "/CN=$CERT_NAME" -config "$TMPDIR_WORK/openssl.cnf" -extensions v3_codesign >/dev/null

P12PW=$("$OPENSSL" rand -base64 24)
P12_ARGS=()
case "$("$OPENSSL" version)" in
  "OpenSSL 3."*) P12_ARGS=(-legacy) ;;
esac

"$OPENSSL" pkcs12 -export "${P12_ARGS[@]}" \
  -inkey "$TMPDIR_WORK/key.pem" -in "$TMPDIR_WORK/cert.pem" -name "$CERT_NAME" \
  -passout "pass:$P12PW" -out "$TMPDIR_WORK/id.p12" >/dev/null

security import "$TMPDIR_WORK/id.p12" -k "$KC" -P "$P12PW" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PW" "$KC" >/dev/null

ID=$(find_id "$KC")
if [[ -z "$ID" ]]; then
  print -u2 -- "创建签名证书后未能从钥匙串读取身份：$KC"
  exit 1
fi

CREATED_KC_PATH=""
print -r -- "$ID"
print -r -- "$KC"
