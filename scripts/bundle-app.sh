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

echo "==> Building Mewty ($CONFIG)..."
swift build -c "$CONFIG" --product Mewty

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
EXECUTABLE="$BIN_DIR/Mewty"
APP_DIR="$ROOT_DIR/build/Mewty.app"
CONTENTS_DIR="$APP_DIR/Contents"

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"

cp "$EXECUTABLE" "$CONTENTS_DIR/MacOS/Mewty"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/Mewty.icns" "$CONTENTS_DIR/Resources/"
install -m 755 "$ROOT_DIR/scripts/mew" "$CONTENTS_DIR/Resources/mew"

# Copy GhosttyTerminal's bundled shell-integration and terminfo resources so
# GhosttyRuntimeResources finds them via Bundle.main.resourceURL.
RESOURCE_BUNDLE="$(find "$BIN_DIR" -maxdepth 1 -name '*_GhosttyTerminal.bundle' -print -quit)"
if [[ -z "$RESOURCE_BUNDLE" ]]; then
  echo "error: could not find *_GhosttyTerminal.bundle in $BIN_DIR" >&2
  exit 1
fi
cp -R "$RESOURCE_BUNDLE" "$CONTENTS_DIR/Resources/"

# Ad-hoc sign the app bundle cleanly (avoid deprecated --deep and surface signing failures).
codesign --force --sign - "$APP_DIR"

echo "==> Bundled: $APP_DIR"
