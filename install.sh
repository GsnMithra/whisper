#!/bin/bash
# Builds Whisper, installs it to /Applications (or ~/Applications), and launches it.
set -euo pipefail
cd "$(dirname "$0")"
./build.sh

DEST=/Applications
if [ ! -w "$DEST" ]; then DEST="$HOME/Applications"; mkdir -p "$DEST"; fi

pkill -x Whisper 2>/dev/null && sleep 0.5 || true

# This app used to be called Utter: remove the old copy so both don't react to fn.
if [ -d "/Applications/Utter.app" ] || [ -d "$HOME/Applications/Utter.app" ]; then
  pkill -x Utter 2>/dev/null || true
  rm -rf "/Applications/Utter.app" "$HOME/Applications/Utter.app"
  tccutil reset Accessibility local.utter.dictation >/dev/null 2>&1 || true
  tccutil reset Microphone local.utter.dictation >/dev/null 2>&1 || true
fi
rm -rf "$DEST/Whisper.app"
cp -R build/Whisper.app "$DEST/"

# An ad-hoc signature changes on every build, so macOS's saved permissions for the old build
# no longer match. Clear Whisper's own entries so macOS asks again cleanly.
if [ "${WHISPER_SIGN_IDENTITY:--}" = "-" ]; then
  tccutil reset Accessibility local.whisper.dictation >/dev/null 2>&1 || true
  tccutil reset Microphone local.whisper.dictation >/dev/null 2>&1 || true
fi

open "$DEST/Whisper.app"
echo "Installed and launched $DEST/Whisper.app"
