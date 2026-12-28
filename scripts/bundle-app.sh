#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-debug}"

case "$CONFIG" in
  debug|release) ;;
  *)
    echo "Usage: $0 [debug|release]" >&2
    exit 1
    ;;
esac

cd "$ROOT_DIR"

echo "==> Building Mewty and mewty-hook ($CONFIG)..."
swift build -c "$CONFIG" --product Mewty
swift build -c "$CONFIG" --product mewty-hook

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
EXECUTABLE="$BIN_DIR/Mewty"
HOOK_EXECUTABLE="$BIN_DIR/mewty-hook"
APP_DIR="$ROOT_DIR/build/Mewty.app"
CONTENTS_DIR="$APP_DIR/Contents"

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Helpers" "$CONTENTS_DIR/Resources"

cp "$EXECUTABLE" "$CONTENTS_DIR/MacOS/Mewty"
cp "$HOOK_EXECUTABLE" "$CONTENTS_DIR/Helpers/mewty-hook"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/Mewty.icns" "$CONTENTS_DIR/Resources/"

# Copy GhosttyTerminal's bundled shell-integration and terminfo resources so
# GhosttyRuntimeResources finds them via Bundle.main.resourceURL.
RESOURCE_BUNDLE="$(find "$BIN_DIR" -maxdepth 1 -name '*_GhosttyTerminal.bundle' -print -quit)"
if [[ -z "$RESOURCE_BUNDLE" ]]; then
  echo "error: could not find *_GhosttyTerminal.bundle in $BIN_DIR" >&2
  exit 1
fi
cp -R "$RESOURCE_BUNDLE" "$CONTENTS_DIR/Resources/"

# Ad-hoc sign with no App Sandbox entitlement so libghostty .exec and libproc work.
codesign --force --sign - --deep "$APP_DIR" >/dev/null 2>&1 || true

echo "==> Bundled: $APP_DIR"
