#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="${HOME}/.local/bin"
SHARE_DIR="${HOME}/.local/share/agent-notify"
MODULE_CACHE="${TMPDIR:-/tmp}/swift-module-cache"

mkdir -p "$BIN_DIR" "$SHARE_DIR" "$MODULE_CACHE"

echo "Compiling agent-notify..."
swiftc -O \
  -module-cache-path "$MODULE_CACHE" \
  -framework AppKit \
  -framework Foundation \
  "$REPO_DIR/src/main.swift" \
  -o "$BIN_DIR/agent-notify"

chmod +x "$REPO_DIR/scripts/focus-t3-code.sh" "$BIN_DIR/agent-notify"

ln -sfn "$REPO_DIR/scripts/focus-t3-code.sh" "$BIN_DIR/focus-t3-code.sh"
ln -sfn "$REPO_DIR/src/main.swift" "$SHARE_DIR/main.swift"

echo "Installed:"
echo "  Binary: $BIN_DIR/agent-notify"
echo "  Hook:   $BIN_DIR/focus-t3-code.sh -> $REPO_DIR/scripts/focus-t3-code.sh"
echo "  Source: $SHARE_DIR/main.swift -> $REPO_DIR/src/main.swift"
