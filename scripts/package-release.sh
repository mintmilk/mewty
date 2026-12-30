#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLIST="$ROOT_DIR/Resources/Info.plist"
PLIST_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")"

REQUESTED_VERSION="${1:-$PLIST_VERSION}"
VERSION="${REQUESTED_VERSION#v}"

if [[ -z "$VERSION" ]]; then
  echo "error: could not determine version from $PLIST" >&2
  exit 1
fi

if [[ "$VERSION" != "$PLIST_VERSION" ]]; then
  echo "error: requested version ($VERSION) does not match Resources/Info.plist ($PLIST_VERSION)" >&2
  exit 1
fi

cd "$ROOT_DIR"

"$ROOT_DIR/scripts/bundle-app.sh" release

APP_DIR="$ROOT_DIR/build/Mewty.app"
OUT_DIR="$ROOT_DIR/build/release"
ARTIFACT_BASE="Mewty-${VERSION}-macos-arm64"
DMG_PATH="$OUT_DIR/${ARTIFACT_BASE}.dmg"
ZIP_PATH="$OUT_DIR/${ARTIFACT_BASE}.zip"
CHECKSUMS_PATH="$OUT_DIR/SHA256SUMS.txt"

codesign --verify --strict "$APP_DIR"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

DMG_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/mewty-dmg.XXXXXX")"
trap 'rm -rf "$DMG_STAGE"' EXIT

echo "==> Packaging $DMG_PATH..."
ditto "$APP_DIR" "$DMG_STAGE/Mewty.app"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create \
  -volname "Mewty" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DMG_PATH" >/dev/null

echo "==> Packaging $ZIP_PATH..."
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"

echo "==> Writing $CHECKSUMS_PATH..."
(
  cd "$OUT_DIR"
  shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > "$(basename "$CHECKSUMS_PATH")"
)

# Remove the staged build/Mewty.app so Spotlight/LaunchServices never lists duplicate Mewty entries.
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$LSREG" -u "$APP_DIR" >/dev/null 2>&1 || true
rm -rf "$APP_DIR"

echo "==> Release artifacts ready:"
cat "$CHECKSUMS_PATH"
