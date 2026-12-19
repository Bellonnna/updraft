#!/bin/zsh
# Build/test that also works inside Codex's workspace-write sandbox
# (SwiftPM's own sandbox-exec can't nest; caches kept inside the repo).
cd "${0:A:h:h}"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_CACHE_DIR="$PWD/.build/swiftpm-cache"
cmd="${1:-build}"; shift 2>/dev/null
swift "$cmd" --disable-sandbox --scratch-path .build --cache-path .build/swiftpm-cache "$@"
