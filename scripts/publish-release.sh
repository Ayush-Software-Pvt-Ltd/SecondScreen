#!/bin/bash
# Publishes the built dmg and apk as the GitHub release for the version in VERSION.
#
# Assets get fixed names (SecondScreen.dmg, SecondScreen.apk) so the website's links,
# .../releases/latest/download/SecondScreen.dmg and .apk, always point at the newest release.
# Release notes come from docs/releases/v<version>.md when it exists, otherwise GitHub generates them.
# Run `make dist` first. Re-running replaces the assets of an existing release.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="$(tr -d '[:space:]' < VERSION)"
TAG="v$VERSION"
REPO="${REPO:-Ayush-Software-Pvt-Ltd/SecondScreen}"
DMG="dist/SecondScreen-$VERSION.dmg"
APK="dist/SecondScreen-Android-$VERSION.apk"
NOTES="docs/releases/$TAG.md"

for f in "$DMG" "$APK"; do
    [[ -f "$f" ]] || { echo "Missing $f. Run 'make dist' first." >&2; exit 1; }
done
if [[ -n "$(git status --porcelain)" ]]; then
    echo "The working tree has uncommitted changes; commit them so the release tag matches the build." >&2
    exit 1
fi
if [[ "$(git rev-parse HEAD)" != "$(git rev-parse '@{u}' 2>/dev/null)" ]]; then
    echo "HEAD is not pushed to its upstream branch; push first so the tag points at a public commit." >&2
    exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp "$DMG" "$STAGE/SecondScreen.dmg"
cp "$APK" "$STAGE/SecondScreen.apk"
(cd "$STAGE" && shasum -a 256 SecondScreen.dmg SecondScreen.apk > SHA256SUMS.txt)

if gh release view "$TAG" --repo "$REPO" > /dev/null 2>&1; then
    echo "Release $TAG exists; replacing its assets."
    gh release upload "$TAG" --repo "$REPO" --clobber "$STAGE"/*
else
    if [[ -f "$NOTES" ]]; then notes=(--notes-file "$NOTES"); else notes=(--generate-notes); fi
    gh release create "$TAG" --repo "$REPO" --target "$(git rev-parse HEAD)" \
        --title "SecondScreen $VERSION" "${notes[@]}" "$STAGE"/*
fi
echo "Published: https://github.com/$REPO/releases/tag/$TAG"
