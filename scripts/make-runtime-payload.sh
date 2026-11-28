#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
usage() {
  cat >&2 <<'EOF'
usage: scripts/make-runtime-payload.sh --output-dir DIR --serial N --version V --cert-sha1 SHA1 [--signing-identity IDENTITY] [--root-public-key KEY]...

Builds the release dylib, helper, tools and Dia importer (make importer), assembles the complete runtime payload, signs every Mach-O with the release certificate, then invokes make-runtime.sh. --signing-identity defaults to --cert-sha1, so the files are signed by exactly the certificate the runtime metadata names. The payload is left in DIR/payload.
EOF
  exit 2
}
OUT="" SERIAL="" VERSION="" CERT="" IDENTITY=""
ROOT_KEYS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --output-dir) shift; OUT="${1:-}" ;;
    --serial) shift; SERIAL="${1:-}" ;;
    --version) shift; VERSION="${1:-}" ;;
    --cert-sha1) shift; CERT="${1:-}" ;;
    --signing-identity) shift; IDENTITY="${1:-}" ;;
    --root-public-key) shift; ROOT_KEYS+=(--root-public-key "${1:-}") ;;
    *) usage ;;
  esac
  shift
done
[ -n "$OUT" ] && [ -n "$SERIAL" ] && [ -n "$VERSION" ] && [ -n "$CERT" ] || usage
OUT="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUT")"
PAYLOAD="$OUT/payload"

echo "[*] Building release runtime components"
make -C "$ROOT" all >/dev/null
make -C "$ROOT" importer >&2
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
swift build -c release --package-path "$ROOT/updater" --build-path "$ROOT/updater/.build" --product arc-alive-update >&2
BIN="$(swift build -c release --package-path "$ROOT/updater" --build-path "$ROOT/updater/.build" --show-bin-path)/arc-alive-update"

rm -rf "$PAYLOAD"
mkdir -p "$PAYLOAD/bin"
for file in apply.sh check-engine.sh signing-identity.sh config.default.json known-releases.txt pinned-release.txt store-root.txt; do
  cp "$ROOT/$file" "$PAYLOAD/$file"
done
cp "$ROOT/build/ArcKeepAlive.dylib" "$PAYLOAD/ArcKeepAlive.dylib"
cp "$BIN" "$PAYLOAD/bin/arc-alive-update"
for tool in inject macho-scan keychain-grant app-swap; do cp "$ROOT/build/$tool" "$PAYLOAD/bin/$tool"; done
cp "$ROOT/build/importer/arc-alive-import" "$PAYLOAD/bin/arc-alive-import"
mkdir -p "$PAYLOAD/licenses"
cp "$ROOT/build/importer/SQLCipher-LICENSE.md" "$PAYLOAD/licenses/SQLCipher-LICENSE.md"
chmod 755 "$PAYLOAD"/bin/* "$PAYLOAD"/apply.sh "$PAYLOAD"/check-engine.sh "$PAYLOAD"/signing-identity.sh

IDENTITY="${IDENTITY:-$CERT}"
echo "[*] Signing Mach-O files with $IDENTITY"
while IFS= read -r file; do
  case "$(file -b "$file")" in
    Mach-O*) codesign --force --sign "$IDENTITY" --timestamp=none "$file" ;;
  esac
done < <(find "$PAYLOAD" -type f -print | LC_ALL=C sort)

echo "[*] Packaging runtime"
"$ROOT/scripts/make-runtime.sh" \
  --payload "$PAYLOAD" \
  --output-dir "$OUT" \
  --serial "$SERIAL" \
  --version "$VERSION" \
  --shell-format 2 \
  --cert-sha1 "$CERT" \
  ${ROOT_KEYS[@]+"${ROOT_KEYS[@]}"}
