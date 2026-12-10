#!/bin/bash
# Builds the Android app.
#
#   scripts/build-android.sh           release APK -> dist/SecondScreen-Android-<version>.apk (signed with a local key)
#   scripts/build-android.sh debug     debug APK   -> android/app/build/outputs/apk/debug/app-debug.apk
#
# The release key is created on first use in ~/.secondscreen-signing (never committed). Keep it: Android only
# installs updates signed with the same key.
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
VERSION="$(cat VERSION)"

if [[ -z "${JAVA_HOME:-}" ]]; then
    for candidate in /opt/homebrew/opt/openjdk@21 /opt/homebrew/opt/openjdk@17 /usr/local/opt/openjdk@21; do
        if [[ -d "$candidate" ]]; then export JAVA_HOME="$candidate/libexec/openjdk.jdk/Contents/Home"; break; fi
    done
fi
if [[ ! -f android/local.properties && -d "$HOME/Library/Android/sdk" ]]; then
    echo "sdk.dir=$HOME/Library/Android/sdk" > android/local.properties
fi

if [[ "$CONFIG" == "release" ]]; then
    SIGNING_DIR="$HOME/.secondscreen-signing"
    KEYSTORE="$SIGNING_DIR/android-release.jks"
    PASSWORD_FILE="$SIGNING_DIR/android-keystore-password"
    mkdir -p "$SIGNING_DIR" && chmod 700 "$SIGNING_DIR"
    if [[ ! -f "$KEYSTORE" ]]; then
        echo "==> Creating the local Android release key ($KEYSTORE)"
        openssl rand -hex 24 > "$PASSWORD_FILE"
        chmod 600 "$PASSWORD_FILE"
        "$JAVA_HOME/bin/keytool" -genkeypair -keystore "$KEYSTORE" -alias secondscreen -keyalg RSA -keysize 3072 \
            -validity 10000 -storepass "$(cat "$PASSWORD_FILE")" -keypass "$(cat "$PASSWORD_FILE")" \
            -dname "CN=SecondScreen Local Release" >/dev/null 2>&1
    fi
    (cd android && ./gradlew --quiet :app:testDebugUnitTest :app:lintRelease :app:assembleRelease)
    mkdir -p dist
    cp android/app/build/outputs/apk/release/app-release.apk "dist/SecondScreen-Android-$VERSION.apk"
    # Newest installed build-tools; run apksigner's jar with our JDK (its wrapper only looks for java on PATH).
    BUILD_TOOLS="$(ls -d "$HOME/Library/Android/sdk/build-tools/"*/ | sort -V | tail -1)"
    "$JAVA_HOME/bin/java" -jar "${BUILD_TOOLS}lib/apksigner.jar" verify --print-certs "dist/SecondScreen-Android-$VERSION.apk" | head -1
    echo "==> dist/SecondScreen-Android-$VERSION.apk"
else
    (cd android && ./gradlew --quiet :app:testDebugUnitTest :app:assembleDebug)
    echo "==> android/app/build/outputs/apk/debug/app-debug.apk"
fi
