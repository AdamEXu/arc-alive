#!/bin/bash
# Prints the SHA-1 of the local code-signing identity in the login keychain,
# creating a self-signed one first if there is none. Exit status 1 if it
# cannot be created or codesign cannot use it.
#   signing-identity.sh [--create]
set -euo pipefail

NAME="${KEEPALIVE_SIGNING_NAME:-Arc Alive Local Signing}"
LEGACY_NAME="Arc Keep-Alive Local Signing"
KC="$HOME/Library/Keychains/login.keychain-db"
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -x "$HERE/bin/keychain-grant" ]; then
  GRANT="$HERE/bin/keychain-grant"
else
  GRANT="$HERE/build/keychain-grant"
fi

find_named_identity() {
  security find-identity -p codesigning "$KC" 2>/dev/null |
    awk -v n="\"$1\"" '/Valid identities only/{exit} index($0, n){print $2; exit}'
}

find_identity() {
  local sha
  sha="$(find_named_identity "$NAME")"
  if [ -z "$sha" ] && [ -z "${KEEPALIVE_SIGNING_NAME:-}" ]; then
    sha="$(find_named_identity "$LEGACY_NAME")"
  fi
  printf '%s\n' "$sha"
}

usable() {
  local probe
  probe="$(mktemp -d)"
  cp /usr/bin/true "$probe/probe"
  codesign --force --sign "$1" --timestamp=none "$probe/probe" >/dev/null 2>&1
  local st=$?
  rm -rf "$probe"
  return $st
}

SHA1="$(find_identity)"
if [ -z "$SHA1" ]; then
  [ "${1:-}" = "--create" ] || exit 1
  echo "[*] Creating code-signing certificate \"$NAME\" in the login keychain" >&2
  TMP="$(mktemp -d)"
  trap 'rm -P -f "$TMP"/* 2>/dev/null; rm -rf "$TMP"' EXIT
  chmod 700 "$TMP"
  cat > "$TMP/req.cnf" <<CNF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF
  PASS="$(/usr/bin/openssl rand -hex 16)"
  (umask 077
   /usr/bin/openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 7300 \
     -config "$TMP/req.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
   /usr/bin/openssl pkcs12 -export -name "$NAME" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
     -out "$TMP/id.p12" -passout "pass:$PASS")
  rm -P -f "$TMP/key.pem"
  security import "$TMP/id.p12" -k "$KC" -f pkcs12 -P "$PASS" -x -T /usr/bin/codesign >/dev/null
  SHA1="$(find_identity)"
  [ -n "$SHA1" ] || { echo "error: imported identity not found" >&2; exit 1; }
fi

# A new key's partition list lacks codesign; without this, macOS asks for the
# keychain password in a dialog when codesign first uses the key. No prompt
# once it is set.
[ -x "$GRANT" ] && "$GRANT" --signing-key "$SHA1" >/dev/null || true
usable "$SHA1" || { echo "error: codesign cannot use \"$NAME\" ($SHA1)" >&2; exit 1; }
echo "$SHA1"
