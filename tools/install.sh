#!/bin/zsh
# Build and install Updraft.app from a local git clone.
#
# No paid Apple Developer ID is needed: locally built apps carry no quarantine flag, so
# Gatekeeper does not block them, and tools/local-identity.sh creates a stable self-signed
# identity on this Mac so macOS permission grants survive future rebuilds and updates.
#
# Usage: zsh tools/install.sh [--no-open]
# To update later: git pull && zsh tools/install.sh

set -eu

NO_OPEN=0
for arg in "$@"; do
  case "$arg" in
    --no-open) NO_OPEN=1 ;;
    -h|--help)
      print -- "用法：zsh tools/install.sh [--no-open]"
      exit 0
      ;;
    *)
      print -u2 -- "未知参数：$arg（用法：zsh tools/install.sh [--no-open]）"
      exit 1
      ;;
  esac
done

ROOT="${0:A:h:h}"
cd "$ROOT"

# 1. Preconditions
OS_VER=$(sw_vers -productVersion 2>/dev/null || true)
OS_MAJOR="${OS_VER%%.*}"
if [[ ! "$OS_MAJOR" =~ '^[0-9]+$' ]] || (( OS_MAJOR < 15 )); then
  print -u2 -- "需要 macOS 15 或更新版本（当前：${OS_VER:-未知}）。"
  exit 1
fi

if ! xcode-select -p >/dev/null 2>&1; then
  print -u2 -- "未检测到 Xcode 或 Command Line Tools，请先运行：xcode-select --install"
  exit 1
fi

SWIFT_VER_OUT=$(swift --version 2>/dev/null || true)
SWIFT_VER=$(print -r -- "$SWIFT_VER_OUT" | sed -nE 's/.*Swift version ([0-9]+(\.[0-9]+)*).*/\1/p' | head -n 1)
SWIFT_MAJOR="${SWIFT_VER%%.*}"
if [[ ! "$SWIFT_MAJOR" =~ '^[0-9]+$' ]] || (( SWIFT_MAJOR < 6 )); then
  print -u2 -- "需要 Swift 6 或更新版本（当前：${SWIFT_VER:-未检测到}），请升级 Xcode 或 Command Line Tools。"
  exit 1
fi

ensure_not_running() {
  if pgrep -x Updraft >/dev/null 2>&1; then
    print -u2 -- "Updraft 正在运行，请先从菜单栏退出 Updraft 后再重新运行安装脚本。"
    exit 1
  fi
}

ensure_not_running

# 2. Build & sign
print -- "正在编译，第一次大约需要几分钟…"
BUILD_LOG=$(mktemp -t updraft-build)
if ! zsh "$ROOT/tools/make-app.sh" >"$BUILD_LOG" 2>&1; then
  tail -n 30 "$BUILD_LOG" >&2
  print -u2 -- "编译失败，完整日志：$BUILD_LOG"
  exit 1
fi
grep -E '警告|首次签名' "$BUILD_LOG" >&2 || true
rm -f "$BUILD_LOG"

SRC="$ROOT/build/Updraft.app"
if [[ ! -d "$SRC" ]]; then
  print -u2 -- "未找到构建产物：$SRC"
  exit 1
fi

# 3. Choose install destination
if [[ -n "${UPDRAFT_INSTALL_DIR:-}" ]]; then
  INSTALL_DIR="$UPDRAFT_INSTALL_DIR"
  mkdir -p "$INSTALL_DIR"
elif [[ -w "/Applications" ]]; then
  INSTALL_DIR="/Applications"
else
  INSTALL_DIR="$HOME/Applications"
  mkdir -p "$INSTALL_DIR"
fi

DEST="${INSTALL_DIR%/}/Updraft.app"
STAGE="${DEST}.new"
BACKUP="${DEST}.old"
NEW_IN_PLACE=0
HAD_BACKUP=0

ensure_not_running

cleanup() {
  rm -rf "$STAGE"
  if (( NEW_IN_PLACE )); then
    rm -rf "$BACKUP"
  fi
}
trap cleanup EXIT

rm -rf "$STAGE" "$BACKUP"
ditto "$SRC" "$STAGE"

if [[ -e "$DEST" ]]; then
  mv "$DEST" "$BACKUP"
  HAD_BACKUP=1
fi

if ! mv "$STAGE" "$DEST"; then
  if (( HAD_BACKUP )) && [[ -e "$BACKUP" ]]; then
    if mv "$BACKUP" "$DEST" 2>/dev/null; then
      print -u2 -- "替换应用失败，已恢复原有安装：$DEST"
    else
      print -u2 -- "替换应用失败，且未能自动恢复；原有应用位于：$BACKUP"
    fi
  else
    print -u2 -- "安装应用失败：$DEST"
  fi
  exit 1
fi
NEW_IN_PLACE=1
rm -rf "$BACKUP"

xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

print -- "已安装到：$DEST"
print -- "首次启动会显示权限引导，按提示完成授权与模型设置即可。"

if (( ! NO_OPEN )); then
  open "$DEST"
fi
