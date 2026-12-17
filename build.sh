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

# Signing. With the identity sign-setup.sh makes, every build has the same designated requirement, so macOS keeps
# Whisper's permissions across rebuilds. WHISPER_SIGN_IDENTITY picks another certificate. Without either the signature
# is ad hoc ("-"), which macOS treats as a new app on every build (see README).
SIGNING="$HOME/Library/Application Support/Whisper/Signing"
KEYCHAIN="$SIGNING/whisper-signing.keychain-db"
if [ -z "${WHISPER_SIGN_IDENTITY:-}" ] && [ -f "$KEYCHAIN" ]; then
  security unlock-keychain -p "$(cat "$SIGNING/keychain-password")" "$KEYCHAIN"
  # codesign only finds identities in keychains on the search list: this one is on it just while it signs.
  SEARCH=()
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line#\"}"
    line="${line%\"}"
    if [ -n "$line" ]; then SEARCH+=("$line"); fi
  done < <(security list-keychains -d user)
  restore_search() { security list-keychains -d user -s ${SEARCH[@]+"${SEARCH[@]}"}; }
  trap restore_search EXIT
  security list-keychains -d user -s ${SEARCH[@]+"${SEARCH[@]}"} "$KEYCHAIN"
  codesign --force --sign "Whisper Local Signing" --keychain "$KEYCHAIN" --timestamp=none \
    --identifier local.whisper.dictation "$APP"
  restore_search
  trap - EXIT
else
  codesign --force --sign "${WHISPER_SIGN_IDENTITY:--}" --identifier local.whisper.dictation "$APP"
fi
echo "Built $APP"
