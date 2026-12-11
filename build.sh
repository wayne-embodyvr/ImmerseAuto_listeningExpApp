#!/bin/zsh
# Builds build/Listening Test.app (universal) with the stimuli from ../audioFile bundled in.
# Needs only the Xcode Command Line Tools. For a quick dev run: swift build && .build/debug/ListeningApp
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --triple arm64-apple-macosx14.0
swift build -c release --triple x86_64-apple-macosx14.0
lipo -create .build/arm64-apple-macosx/release/ListeningApp .build/x86_64-apple-macosx/release/ListeningApp \
  -output .build/ListeningApp-universal

APP="build/Listening Test.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Audio"
cp .build/ListeningApp-universal "$APP/Contents/MacOS/ListeningApp"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Stimuli: every WAV in ../audioFile (plus experiment.json if there is one there).
if ls ../audioFile/*.wav >/dev/null 2>&1; then cp ../audioFile/*.wav "$APP/Contents/Resources/Audio/"; fi
if [[ -f ../audioFile/experiment.json ]]; then cp ../audioFile/experiment.json "$APP/Contents/Resources/Audio/"; fi
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $APP"
