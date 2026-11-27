#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT:-$ROOT/dist/Arc Alive Installer.zip}"
SEED_MANIFEST="${SEED_MANIFEST:-}"
RUNTIME_SERIAL="${RUNTIME_SERIAL:-}"
RUNTIME_VERSION="${RUNTIME_VERSION:-}"
STAGE="$ROOT/build/release-stage"
FOLDER="$STAGE/Arc Alive Installer"

usage() {
  echo "usage: SEED_MANIFEST=/path/to/stable.json RUNTIME_SERIAL=N RUNTIME_VERSION=V scripts/make-release.sh" >&2
  exit 2
}
[ $# -eq 0 ] || usage
[ -f "$SEED_MANIFEST" ] || usage
case "$RUNTIME_SERIAL" in ''|*[!0-9]*) usage ;; esac
[ -n "$RUNTIME_VERSION" ] || usage

make -C "$ROOT"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
SWIFT_ARGS=(-c release --package-path "$ROOT/updater" --build-path "$ROOT/updater/.build")
swift build "${SWIFT_ARGS[@]}" --product arc-alive-update
SWIFT_BIN="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)"

echo "[*] Assembling installer folder"
rm -rf "$STAGE"
mkdir -p "$FOLDER/Payload/bin"
cp "$ROOT/installer/Install Arc Alive.command" "$FOLDER/"
cp "$ROOT/installer/Uninstall Arc Alive.command" "$FOLDER/"
cp "$ROOT/installer/READ ME FIRST.txt" "$FOLDER/"
chmod 755 "$FOLDER/Install Arc Alive.command" "$FOLDER/Uninstall Arc Alive.command"
cp "$ROOT/installer/common.sh" "$FOLDER/"
cp "$ROOT/apply.sh" "$ROOT/check-engine.sh" "$ROOT/signing-identity.sh" "$ROOT/config.default.json" "$ROOT/known-releases.txt" "$ROOT/pinned-release.txt" "$FOLDER/Payload/"
chmod 755 "$FOLDER/Payload/apply.sh" "$FOLDER/Payload/check-engine.sh" "$FOLDER/Payload/signing-identity.sh"
cp "$ROOT/build/ArcKeepAlive.dylib" "$FOLDER/Payload/"
cp "$ROOT/build/inject" "$ROOT/build/macho-scan" "$ROOT/build/keychain-grant" "$ROOT/build/app-swap" "$FOLDER/Payload/bin/"
cp "$SWIFT_BIN/arc-alive-update" "$FOLDER/Payload/bin/"
cp "$SEED_MANIFEST" "$FOLDER/seed-manifest.json"
printf '{"serial":%s,"version":"%s"}' "$RUNTIME_SERIAL" "$RUNTIME_VERSION" > "$FOLDER/Payload/runtime.json"
chmod 755 "$FOLDER/Payload/bin/"*
xattr -cr "$FOLDER" 2>/dev/null || true
if [ -n "${STAGE_ONLY:-}" ]; then
  echo "[*] Staged: $FOLDER"
  exit 0
fi

echo "[*] Creating zip"
mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"
(
  cd "$STAGE"
  TZ=UTC find . -mindepth 1 -exec touch -h -t 202001010000 {} +
  TZ=UTC find . -mindepth 1 -print | LC_ALL=C sort | TZ=UTC zip -qyX "$OUT" -@
)
shasum -a 256 "$OUT"
echo "[*] Done: $OUT"
