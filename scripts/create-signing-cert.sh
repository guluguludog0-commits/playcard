#!/bin/zsh
# Creates a self-signed code-signing certificate in its own keychain file
# (signing/playcard.keychain-db). It never touches your login keychain.
#
# Why: macOS remembers the Accessibility permission per code signature. Ad-hoc
# signatures change on every build, so you'd have to re-grant the permission after
# each rebuild. A stable local certificate avoids that. Delete signing/ to undo.
set -euo pipefail
cd "${0:A:h}/.."

DIR=signing
KC=$PWD/$DIR/playcard.keychain-db
[[ -f $KC ]] && { echo "Signing keychain already exists: $KC"; exit 0; }
command -v openssl >/dev/null || { echo "openssl not found; using ad-hoc signing"; exit 1; }

mkdir -p "$DIR"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$TMP/key.pem" -out "$DIR/cert.pem" \
  -subj "/CN=PlayCard Local Signing" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  -addext "basicConstraints=critical,CA:false" 2>/dev/null
openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$DIR/cert.pem" \
  -out "$TMP/id.p12" -passout pass:playcard -name "PlayCard Local Signing"

security create-keychain -p playcard "$KC"
security set-keychain-settings "$KC"          # no auto-lock
security unlock-keychain -p playcard "$KC"
security import "$TMP/id.p12" -k "$KC" -P playcard -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k playcard "$KC" >/dev/null 2>&1 || true
echo "Created local signing certificate in $KC"
