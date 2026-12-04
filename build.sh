#!/bin/bash
# Builds build/Whisper.app (release, Apple silicon).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --arch arm64

# The app icon is drawn from Resources/Logo.png by the app's own code (WhisperLogo.swift).
if [ ! -f Resources/AppIcon.icns ] || [ Resources/Logo.png -nt Resources/AppIcon.icns ]; then
  rm -rf build/AppIcon.iconset && mkdir -p build
  WHISPER_LOGO=Resources/Logo.png .build/arm64-apple-macosx/release/Whisper --render-icon build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
fi

APP=build/Whisper.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/arm64-apple-macosx/release/Whisper "$APP/Contents/MacOS/Whisper"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/Logo.png "$APP/Contents/Resources/Logo.png"
mkdir -p "$APP/Contents/Resources/Fonts"
cp Resources/Fonts/* "$APP/Contents/Resources/Fonts/"   # Inter Tight (SIL Open Font License)

# "-" = ad-hoc signature. Set WHISPER_SIGN_IDENTITY to a code-signing certificate name to keep
# macOS permissions across rebuilds (see README).
codesign --force --sign "${WHISPER_SIGN_IDENTITY:--}" --identifier local.whisper.dictation "$APP"
echo "Built $APP"
