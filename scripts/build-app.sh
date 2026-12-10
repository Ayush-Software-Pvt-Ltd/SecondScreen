#!/bin/bash
# Builds SecondScreen.app as a universal (Apple silicon + Intel) binary, signs it and zips it.
# Release builds also produce the drag-to-install dmg via scripts/build-dmg.sh.
#
#   scripts/build-app.sh            release build -> dist/SecondScreen.app, dist/SecondScreen-<version>.zip
#   scripts/build-app.sh debug      debug build   -> dist/debug/SecondScreen.app (enables test-only flags)
#
# Signing uses the "SecondScreen Local Signing" identity from ~/.secondscreen-signing (signing material lives there).
# A stable signature lets macOS keep Screen Recording permission across updates. Without it, the app is ad-hoc signed.
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
VERSION="$(cat VERSION)"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
BUNDLE_ID="app.secondscreen.mac"

if [[ "$CONFIG" == "release" ]]; then
    OUT="dist"
else
    OUT="dist/debug"
fi
APP="$OUT/SecondScreen.app"

echo "==> Building $CONFIG (arm64 + x86_64)"
swift build -c "$CONFIG" --arch arm64 --arch x86_64 --product SecondScreen
BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --arch x86_64 --show-bin-path)"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/SecondScreen" "$APP/Contents/MacOS/SecondScreen"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUMBER/" Resources/Info.plist > "$APP/Contents/Info.plist"
printf "APPL????" > "$APP/Contents/PkgInfo"

if [[ ! -f Resources/AppIcon.icns ]]; then
    echo "==> Rendering app icon"
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    swift scripts/make-icon.swift "$ICONSET" >/dev/null
    iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

SIGNING_DIR="$HOME/.secondscreen-signing"
KEYCHAIN="$SIGNING_DIR/build.keychain-db"
IDENTITY=""
if [[ -f "$KEYCHAIN" && -f "$SIGNING_DIR/keychain-password" ]]; then
    security unlock-keychain -p "$(cat "$SIGNING_DIR/keychain-password")" "$KEYCHAIN"
    IDENTITY="$(security find-identity -p codesigning "$KEYCHAIN" | awk '/SecondScreen Local Signing/ { print $2; exit }')"
fi

if [[ -n "$IDENTITY" ]]; then
    echo "==> Signing with SecondScreen Local Signing ($IDENTITY)"
    codesign --force --options runtime --timestamp=none --identifier "$BUNDLE_ID" --sign "$IDENTITY" "$APP"
else
    echo "==> No local signing identity found; signing ad-hoc (macOS will ask for permissions again after updates)"
    codesign --force --options runtime --identifier "$BUNDLE_ID" --sign - "$APP"
fi
codesign --verify --strict --verbose=1 "$APP"
lipo -info "$APP/Contents/MacOS/SecondScreen"

if [[ "$CONFIG" == "release" ]]; then
    ZIP="$OUT/SecondScreen-$VERSION.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    echo "==> $ZIP"
    scripts/build-dmg.sh
fi
echo "==> Done: $APP"
