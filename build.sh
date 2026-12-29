#!/usr/bin/env bash
# build.sh — compile Awake.app from source with Command Line Tools only.
#
# Usage:
#   ./build.sh                      # build into ./build/Awake.app
#   ./build.sh /Applications        # build straight into /Applications
#   DEST=/Applications ./build.sh   # same, via env
#   ./build.sh --regen-icon         # re-render Awake.icns from make-icon.swift first
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="Awake"
TARGET="${TARGET:-arm64-apple-macos26.0}"

DEST="${DEST:-}"
REGEN_ICON=0
for arg in "$@"; do
  case "$arg" in
    --regen-icon) REGEN_ICON=1 ;;
    *) DEST="$arg" ;;
  esac
done
DEST="${DEST:-$REPO/build}"

APP="$DEST/$APP_NAME.app"
CONTENTS="$APP/Contents"

echo "==> Building $APP_NAME.app"
echo "    repo:   $REPO"
echo "    dest:   $DEST"
echo "    target: $TARGET"

command -v swiftc >/dev/null || { echo "error: swiftc not found. Install Command Line Tools: xcode-select --install" >&2; exit 1; }

ICNS="$REPO/assets/$APP_NAME.icns"
if [ "$REGEN_ICON" = "1" ] || [ ! -f "$ICNS" ]; then
  echo "==> Generating icon from make-icon.swift"
  TMP_ICON="$(mktemp -d)"
  swiftc -O -framework AppKit "$REPO/make-icon.swift" -o "$TMP_ICON/mkicon"
  "$TMP_ICON/mkicon" "$TMP_ICON"
  mkdir -p "$REPO/assets"
  iconutil -c icns "$TMP_ICON/$APP_NAME.iconset" -o "$ICNS"
  rm -rf "$TMP_ICON"
fi

echo "==> Compiling App.swift"
BIN_TMP="$(mktemp -d)"
swiftc -O -parse-as-library -target "$TARGET" \
  -framework AppKit -framework SwiftUI -framework ServiceManagement -framework QuartzCore \
  "$REPO/App.swift" -o "$BIN_TMP/$APP_NAME"

echo "==> Assembling bundle"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$REPO/Info.plist" "$CONTENTS/Info.plist"
cp "$BIN_TMP/$APP_NAME" "$CONTENTS/MacOS/$APP_NAME"
cp "$ICNS" "$CONTENTS/Resources/$APP_NAME.icns"
chmod +x "$CONTENTS/MacOS/$APP_NAME"
cp "$REPO/grant.sh" "$REPO/uninstall.sh" "$CONTENTS/Resources/"
chmod +x "$CONTENTS/Resources/grant.sh" "$CONTENTS/Resources/uninstall.sh"
rm -rf "$BIN_TMP"

SIGNING_IDENTITY="${SIGNING_IDENTITY:-}"
if [ -z "$SIGNING_IDENTITY" ]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q "C7B8919E415AD595AA4B8AE2E2C303AA9CA4D52F"; then
    SIGNING_IDENTITY="C7B8919E415AD595AA4B8AE2E2C303AA9CA4D52F"
  else
    SIGNING_IDENTITY="-"
  fi
fi

echo "==> Codesigning ($SIGNING_IDENTITY)"
codesign --force --deep --sign "$SIGNING_IDENTITY" "$APP"
codesign --verify --strict "$APP"

echo ""
echo "Built and verified: $APP"
