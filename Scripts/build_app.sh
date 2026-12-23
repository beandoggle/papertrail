#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

swift build --disable-sandbox -c release --product PaperTrailApp
BIN_DIR="$(swift build --disable-sandbox -c release --show-bin-path)"

APP_DIR="$ROOT_DIR/build/Paper Trail.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$BIN_DIR/PaperTrailApp" "$APP_DIR/Contents/MacOS/PaperTrailApp"
cp "$ROOT_DIR/Packaging/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$ROOT_DIR/Packaging/PaperTrail.icns" "$APP_DIR/Contents/Resources/PaperTrail.icns"
cp "$ROOT_DIR/Packaging/PaperTrailDocument.icns" "$APP_DIR/Contents/Resources/PaperTrailDocument.icns"
codesign --force --deep --sign - "$APP_DIR"

echo "Built $APP_DIR"
