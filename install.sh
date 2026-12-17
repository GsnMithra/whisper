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
# macOS keeps Whisper's permissions for as long as its designated requirement stays the same: build after build with
# the identity sign-setup.sh makes, never with an ad-hoc signature (that changes every build). When it changes, clear
# Whisper's old entries so macOS asks again cleanly instead of showing permissions that no longer apply.
requirement() { codesign -d -r- "$1" 2>/dev/null | sed -n 's/^#* *designated => //p' || true; }
BEFORE="$(requirement "$DEST/Whisper.app")"
rm -rf "$DEST/Whisper.app"
cp -R build/Whisper.app "$DEST/"

if [ "$BEFORE" != "$(requirement "$DEST/Whisper.app")" ]; then
  echo "Signature changed: macOS will ask for Whisper's permissions again."
  tccutil reset Accessibility local.whisper.dictation >/dev/null 2>&1 || true
  tccutil reset Microphone local.whisper.dictation >/dev/null 2>&1 || true
  tccutil reset ScreenCapture local.whisper.dictation >/dev/null 2>&1 || true
fi

open "$DEST/Whisper.app"
echo "Installed and launched $DEST/Whisper.app"
