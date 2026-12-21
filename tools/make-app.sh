#!/bin/zsh
# Build Updraft as a real .app bundle so macOS permissions (TCC) belong to Updraft itself.
# usage: tools/make-app.sh [--permissions] [--scratch <dir>]
#   --permissions  open the app in permission-request mode (shows every system prompt, then a status dialog)
# Output: build/Updraft.app (ad-hoc signed unless UPDRAFT_SIGN_ID names a codesigning identity).
# Signing: uses the "Updraft Local Signing" identity from the login keychain when present (grants survive
# rebuilds), else ad-hoc (grants tied to the binary hash: re-grant after each rebuild). UPDRAFT_SIGN_ID overrides.
# Run a bundled tool with Updraft's permissions:  open -W -n build/Updraft.app --args --exec updraft-demo cua-bench
#   → output in ~/Library/Logs/Updraft/exec-latest.log
set -eu
ROOT="${0:A:h:h}"; cd "$ROOT"
PERM=0; [[ "${1:-}" == "--permissions" ]] && PERM=1
tools/build.sh build -c release --product Updraft >/dev/null
tools/build.sh build -c release --product updraft-demo >/dev/null
tools/build.sh build -c release --product updraft-cua-mcp >/dev/null
BIN=".build/release"
APP="$ROOT/build/Updraft.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Updraft" "$BIN/updraft-demo" "$BIN/updraft-cua-mcp" "$APP/Contents/MacOS/"
[[ -f "$ROOT/assets/AppIcon.icns" ]] && cp "$ROOT/assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
VERSION=$(git describe --always --dirty 2>/dev/null || echo dev)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.updraft.app</string>
  <key>CFBundleName</key><string>Updraft</string>
  <key>CFBundleDisplayName</key><string>Updraft</string>
  <key>CFBundleExecutable</key><string>Updraft</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Updraft 在内存中缓冲最近几秒的声音，用于唤醒和对话；除非你开始录制，否则不会写入磁盘。</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Updraft 只在本机识别唤醒词（不上传云端）。</string>
  <key>NSScreenCaptureUsageDescription</key><string>Updraft 需要按需看屏幕来理解你在做什么。</string>
  <key>NSAppleEventsUsageDescription</key><string>Updraft 的基准测试会控制 TextEdit 来测量操作速度；只有你明确运行测试时才会发送。</string>
</dict></plist>
PLIST
# Prefer the local self-signed identity (stable designated requirement → permissions survive rebuilds).
LOCAL_ID=$(security find-identity -p codesigning 2>/dev/null | awk '/"Updraft Local Signing"/ {print $2; exit}')
SIGN="${UPDRAFT_SIGN_ID:-${LOCAL_ID:--}}"
for f in updraft-demo updraft-cua-mcp; do codesign --force -s "$SIGN" -i "dev.updraft.$f" "$APP/Contents/MacOS/$f"; done
codesign --force -s "$SIGN" "$APP"
codesign --verify --deep --strict "$APP" && echo "built $APP (signed: $SIGN)"
if (( PERM )); then open -n "$APP" --args --permissions; fi
