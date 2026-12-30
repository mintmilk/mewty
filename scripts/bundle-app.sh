#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-debug}"

case "$MODE" in
  debug)
    CONFIG="debug"
    APP_NAME="Mewty Dev"
    BUNDLE_ID="dev.mewty.terminal.dev"
    INSTALL_TO_APPS=false
    ;;
  release)
    CONFIG="release"
    APP_NAME="Mewty"
    BUNDLE_ID="dev.mewty.terminal"
    INSTALL_TO_APPS=false
    ;;
  install)
    CONFIG="release"
    APP_NAME="Mewty"
    BUNDLE_ID="dev.mewty.terminal"
    INSTALL_TO_APPS=true
    ;;
  *)
    echo "Usage: $0 [debug|release|install]" >&2
    exit 1
    ;;
esac

cd "$ROOT_DIR"

echo "==> Building Mewty ($CONFIG)..."
swift build -c "$CONFIG" --product Mewty

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
EXECUTABLE="$BIN_DIR/Mewty"
APP_DIR="$ROOT_DIR/build/$APP_NAME.app"
CONTENTS_DIR="$APP_DIR/Contents"

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"

cp "$EXECUTABLE" "$CONTENTS_DIR/MacOS/Mewty"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/Mewty.icns" "$CONTENTS_DIR/Resources/"
install -m 755 "$ROOT_DIR/scripts/mew" "$CONTENTS_DIR/Resources/mew"

if [[ "$CONFIG" == "debug" ]]; then
  PLIST="$CONTENTS_DIR/Info.plist"
  GIT_SHA="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo local)"
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$PLIST"
  /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$PLIST"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$PLIST"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion dev-$GIT_SHA" "$PLIST"
fi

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

if [[ "$INSTALL_TO_APPS" == true ]]; then
  INSTALL_DIR="/Applications/Mewty.app"
  LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  rm -rf "$INSTALL_DIR"
  ditto "$APP_DIR" "$INSTALL_DIR"
  # Remove the staged build/Mewty.app so Spotlight/Apps never lists duplicate Mewty entries.
  "$LSREG" -u "$APP_DIR" >/dev/null 2>&1 || true
  rm -rf "$APP_DIR"
  "$LSREG" -f "$INSTALL_DIR" >/dev/null 2>&1 || true
  codesign --verify --strict "$INSTALL_DIR"
  if [[ -d "$HOME/.local/bin" ]]; then
    ln -sfn "$INSTALL_DIR/Contents/Resources/mew" "$HOME/.local/bin/mew"
  fi
  echo "==> Installed: $INSTALL_DIR"
else
  echo "==> Bundled: $APP_DIR ($BUNDLE_ID)"
fi
