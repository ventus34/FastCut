#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_FLAGS=()
if [[ -n "${SWIFT_BUILD_FLAGS:-}" ]]; then
    read -r -a BUILD_FLAGS <<< "$SWIFT_BUILD_FLAGS"
fi

swift build -c release ${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"}

BIN_PATH="$(swift build -c release ${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"} --show-bin-path)/FastCut"
APP_DIR="$ROOT_DIR/build/FastCut.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR"

cp "$BIN_PATH" "$MACOS_DIR/FastCut"
cp "$ROOT_DIR/FastCut/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

if [[ -n "${APP_VERSION:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$CONTENTS_DIR/Info.plist"
fi

if [[ -n "${APP_BUILD:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD" "$CONTENTS_DIR/Info.plist"
fi

codesign --force --sign - --entitlements "$ROOT_DIR/FastCut/Resources/FastCut.entitlements" "$APP_DIR"

echo "Built $APP_DIR"
