#!/bin/bash
# Makes Whisper's signing identity, once: a self-signed code-signing certificate ("Whisper Local Signing") in a
# keychain of its own. Builds signed with it keep the same designated requirement, so macOS keeps Whisper's
# permissions (Accessibility, Microphone, Screen Recording) and its keychain access across rebuilds. build.sh signs
# with it whenever it exists. Your login keychain, its password and the keychain search list are left as they are.
set -euo pipefail

DIR="$HOME/Library/Application Support/Whisper/Signing"
KEYCHAIN="$DIR/whisper-signing.keychain-db"
NAME="Whisper Local Signing"

if [ -f "$KEYCHAIN" ]; then
  echo "Already set up: $KEYCHAIN"
  exit 0
fi

mkdir -p "$DIR"
chmod 700 "$DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT

# The keychain's own password: random, kept next to it for build.sh (it guards nothing else).
PASSWORD="$(/usr/bin/openssl rand -hex 24)"
(umask 077 && printf '%s' "$PASSWORD" > "$DIR/keychain-password")

cat > "$WORK/certificate.cnf" <<EOF
[req]
distinguished_name = name
x509_extensions = signing
prompt = no
[name]
CN = $NAME
[signing]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -days 7300 -nodes -config "$WORK/certificate.cnf" \
  -keyout "$WORK/key.pem" -out "$WORK/certificate.pem" 2>/dev/null
TRANSFER="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/certificate.pem" -name "$NAME" \
  -out "$WORK/identity.p12" -passout "pass:$TRANSFER"

# create-keychain also adds the new keychain to the search list: put the list back as it was, so no other app
# ever looks in it (or asks to unlock it). build.sh puts it on the list only for the moment it signs.
SEARCH=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line#\"}"
  line="${line%\"}"
  if [ -n "$line" ]; then SEARCH+=("$line"); fi
done < <(security list-keychains -d user)

security create-keychain -p "$PASSWORD" "$KEYCHAIN"
if [ "${#SEARCH[@]}" -gt 0 ]; then security list-keychains -d user -s "${SEARCH[@]}"; fi
security set-keychain-settings "$KEYCHAIN" # no automatic locking; build.sh unlocks it after a restart
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -f pkcs12 -P "$TRANSFER" -T /usr/bin/codesign >/dev/null
# Lets codesign use the key without a dialog.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null

echo "Made \"$NAME\" in $KEYCHAIN"
