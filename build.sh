#!/bin/bash
# Builds Noty.app with the Swift command-line toolchain (no Xcode required).
#   ./build.sh          release build
#   ./build.sh debug    fast build, no optimisation
#   ./build.sh run      build then relaunch the app
#
# Set MARKETING_VERSION / BUILD_NUMBER to stamp the bundle (CI does this from the tag).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/Noty.app"
BIN_DIR="$ROOT/build/.noty-bin"
SDK="$(xcrun --show-sdk-path --sdk macosx)"
MODE="${1:-release}"

MARKETING_VERSION="${MARKETING_VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"

OPT="-O"
[ "$MODE" = "debug" ] && OPT="-Onone"

rm -rf "$APP"
rm -rf "$BIN_DIR"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
mkdir -p "$BIN_DIR"
trap 'rm -rf "$BIN_DIR"' EXIT

echo "→ compiling ($MODE) $MARKETING_VERSION ($BUILD_NUMBER)"
# Releases ship one DMG per architecture — a universal binary cost a third of
# the download for a slice each Mac ignores. BUILD_ARCHS picks the slice(s);
# the default keeps local release builds universal, which is convenient for
# testing both, and debug builds stay native-only for speed.
ARCHES=(${BUILD_ARCHS:-arm64 x86_64})
[ "$MODE" = "debug" ] && ARCHES=("$(uname -m)")
for ARCH in "${ARCHES[@]}"; do
    echo "→ compiling $ARCH"
    swiftc $OPT -parse-as-library -swift-version 5 \
        -target "${ARCH}-apple-macosx15.0" \
        -sdk "$SDK" \
        "$ROOT"/Sources/*.swift \
        -o "$BIN_DIR/Noty-$ARCH"
done
if [ "${#ARCHES[@]}" -gt 1 ]; then
    lipo -create "$BIN_DIR/Noty-arm64" "$BIN_DIR/Noty-x86_64" \
        -output "$APP/Contents/MacOS/Noty"
    lipo -info "$APP/Contents/MacOS/Noty" | grep -Eq 'arm64.*x86_64|x86_64.*arm64'
else
    cp "$BIN_DIR/Noty-${ARCHES[0]}" "$APP/Contents/MacOS/Noty"
fi

cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $MARKETING_VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
[ -f "$ROOT/Resources/AppIcon.icns" ] && cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"
for LOCALIZATION in "$ROOT"/Resources/*.lproj; do
    [ -d "$LOCALIZATION" ] && cp -R "$LOCALIZATION" "$APP/Contents/Resources/"
done
[ -f "$ROOT/LICENSE" ] && cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"

printf 'APPL????' > "$APP/Contents/PkgInfo"

IDENTITY="${CODESIGN_IDENTITY:--}"
SIGN_OPTS=(--force --sign "$IDENTITY")
[ "$IDENTITY" != "-" ] && SIGN_OPTS+=(--options runtime --timestamp)

codesign "${SIGN_OPTS[@]}" "$APP"
codesign --verify --deep --strict "$APP" && echo "✓ signature valid"

echo "✓ built $APP"

if [ "$MODE" = "run" ] || [ "${2:-}" = "run" ]; then
    pkill -x Noty 2>/dev/null || true
    sleep 0.4
    open "$APP"
    echo "✓ launched"
fi
