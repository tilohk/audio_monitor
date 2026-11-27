#!/bin/bash
# Builds audio_monitor.app into ./build.
# Set SIGN_ID to a code-signing identity to keep the audio-capture permission across rebuilds
# (ad-hoc signing, the default, makes macOS ask again after every rebuild).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --arch arm64

APP=build/audio_monitor.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/arm64-apple-macosx/release/audio_monitor "$APP/Contents/MacOS/audio_monitor"
cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign "${SIGN_ID:--}" "$APP"
echo "Built $APP"
