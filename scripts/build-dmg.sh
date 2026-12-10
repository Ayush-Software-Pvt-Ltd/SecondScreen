#!/bin/bash
# Builds dist/SecondScreen-<version>.dmg (drag-to-install disk image) from dist/SecondScreen.app.
#
#   scripts/build-dmg.sh      (run scripts/build-app.sh release first; make dmg does both)
#
# The Finder layout is applied with AppleScript, which needs Automation permission for Finder.
# If that step fails the dmg is still produced (app + Applications link), just without the layout.
# Signing material lives in ~/.secondscreen-signing; the dmg is signed with the same identity if present.
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="$(cat VERSION)"
APP="dist/SecondScreen.app"
DMG="dist/SecondScreen-$VERSION.dmg"
VOL="SecondScreen"
[[ -d "$APP" ]] || { echo "error: $APP not found; run scripts/build-app.sh release first" >&2; exit 1; }

# Layout constants (points), shared by the background renderer and the Finder layout.
# Positions are icon centres measured from the top-left of the window content area.
WIN_W=540; WIN_H=380; TITLEBAR=28
APP_X=150; APPS_X=390; ICON_Y=170; ICON_SIZE=128
# Optional vertical correction for Finder icon placement (0 = positions map 1:1).
# Note: when Finder shows hidden files (Cmd-Shift-.), .background appears in the window and
# pushes the icons around. That only affects Macs with that toggle on; parking .background
# off-screen instead would give every user a scrollbar, so it is left alone on purpose.
FINDER_Y_OFFSET=${FINDER_Y_OFFSET:-0}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/secondscreen-dmg.XXXXXX")"
MNT="/Volumes/$VOL"
RW="$WORK/rw.dmg"
DEVICE=""

cleanup() {
    if [[ -n "$DEVICE" ]]; then hdiutil detach "$DEVICE" -force >/dev/null 2>&1 || true; fi
    rm -rf "$WORK"
}
trap cleanup EXIT

# Detach stale mounts of a previous run.
for stale in "/Volumes/$VOL" "/Volumes/$VOL "[0-9]*; do
    if [[ -d "$stale" ]] && hdiutil info | grep -q "$stale\$"; then
        echo "==> Detaching stale mount $stale"
        hdiutil detach "$stale" -force >/dev/null 2>&1 || true
    fi
done

echo "==> Rendering background"
mkdir -p "$WORK/bg"
swift scripts/make-dmg-background.swift "$WORK/bg" "$WIN_W" "$WIN_H" "$APP_X" "$APPS_X" "$ICON_Y" "$ICON_SIZE" >/dev/null
tiffutil -cathidpicheck "$WORK/bg/background.png" "$WORK/bg/background@2x.png" -out "$WORK/background.tiff" >/dev/null 2>&1

echo "==> Creating writable image"
mkdir -p "$WORK/src/.background"
ditto "$APP" "$WORK/src/SecondScreen.app"
ln -s /Applications "$WORK/src/Applications"
cp "$WORK/background.tiff" "$WORK/src/.background/background.tiff"
chflags hidden "$WORK/src/.background"   # hidden from the start
hdiutil create -quiet -srcfolder "$WORK/src" -volname "$VOL" -fs HFS+ -format UDRW -ov "$RW"

ATTACH="$(hdiutil attach "$RW" -noautoopen -nobrowse -readwrite -mountpoint "$MNT" 2>/dev/null)" \
    || ATTACH="$(hdiutil attach "$RW" -noautoopen -nobrowse -readwrite)"
DEVICE="$(echo "$ATTACH" | awk '/^\/dev\// { print $1; exit }')"
MNT="$(echo "$ATTACH" | awk -F'\t' '/Apple_HFS/ { print $NF; exit }')"

# Hide helper items so they never show even with "show all files" on.
chflags hidden "$MNT/.background" 2>/dev/null || true
SetFile -a V "$MNT/.background" 2>/dev/null || true
for h in .fseventsd .Trashes; do [[ -e "$MNT/$h" ]] && chflags hidden "$MNT/$h" 2>/dev/null || true; done

echo "==> Applying Finder layout"
if osascript <<OSA 2>"$WORK/osa.err"
tell application "Finder"
    tell disk "$(basename "$MNT")"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        try
            set pathbar visible of container window to false
        end try
        set sidebar width of container window to 0
        set the bounds of container window to {200, 120, $((200 + WIN_W)), $((120 + WIN_H + TITLEBAR))}
        set opts to the icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to $ICON_SIZE
        set text size of opts to 13
        set background picture of opts to file ".background:background.tiff"
        set position of item "SecondScreen.app" of container window to {$APP_X, $((ICON_Y - FINDER_Y_OFFSET))}
        set position of item "Applications" of container window to {$APPS_X, $((ICON_Y - FINDER_Y_OFFSET))}
        select {}
        update without registering applications
        delay 3
        close
    end tell
end tell
OSA
then
    sync; sleep 1
    if [[ -f "$MNT/.DS_Store" ]]; then
        chflags hidden "$MNT/.DS_Store" 2>/dev/null || true
    else
        echo "error: Finder layout ran but no .DS_Store was written" >&2; exit 1
    fi
else
    echo "warning: Finder layout step failed (grant Automation permission for Finder?); the dmg will have no custom layout" >&2
    sed 's/^/    /' "$WORK/osa.err" >&2 || true
fi

chmod -Rf go-w "$MNT" 2>/dev/null || true
sync
hdiutil detach "$DEVICE" -quiet || hdiutil detach "$DEVICE" -force -quiet
DEVICE=""

echo "==> Compressing $DMG"
rm -f "$DMG"
hdiutil convert "$RW" -quiet -format UDZO -imagekey zlib-level=9 -o "$DMG"

SIGNING_DIR="$HOME/.secondscreen-signing"
KEYCHAIN="$SIGNING_DIR/build.keychain-db"
IDENTITY=""
if [[ -f "$KEYCHAIN" && -f "$SIGNING_DIR/keychain-password" ]]; then
    security unlock-keychain -p "$(cat "$SIGNING_DIR/keychain-password")" "$KEYCHAIN"
    IDENTITY="$(security find-identity -p codesigning "$KEYCHAIN" | awk '/SecondScreen Local Signing/ { print $2; exit }')"
fi
if [[ -n "$IDENTITY" ]]; then
    echo "==> Signing dmg"
    codesign --force --timestamp=none --sign "$IDENTITY" "$DMG"
else
    echo "==> No signing identity; dmg left unsigned"
fi
echo "==> $DMG"
