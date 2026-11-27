#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE="${ENGINE:-}"
ARC_APP="${ARC_APP:-/Applications/Arc.app}"
OUT="${OUT:-$ROOT/dist/Arc Alive Installer.zip}"
STAGE="$ROOT/build/release-stage"
FOLDER="$STAGE/Arc Alive Installer"

usage() {
  echo "usage: ENGINE=/path/to/ArcCore.framework scripts/make-release.sh" >&2
  echo "       scripts/make-release.sh            # without a replacement engine" >&2
  exit 2
}
[ $# -eq 0 ] || usage

case "$ARC_APP" in
  *.app) ARC_BIN="$ARC_APP/Contents/MacOS/Arc" ;;
  *) ARC_BIN="$ARC_APP" ;;
esac
[ -f "$ARC_BIN" ] || { echo "error: official Arc binary not found at $ARC_BIN" >&2; exit 1; }

make -C "$ROOT"

if [ -n "$ENGINE" ]; then
  [ -d "$ENGINE" ] || { echo "error: ENGINE is not a framework directory: $ENGINE" >&2; exit 1; }
  ENGINE="$(cd "$ENGINE" && pwd -P)"
  echo "[*] Checking replacement engine"
  "$ROOT/check-engine.sh" "$ENGINE" "$ARC_BIN"
fi

echo "[*] Assembling installer folder"
rm -rf "$STAGE"
mkdir -p "$FOLDER/Payload/bin"
cp "$ROOT/installer/Install Arc Alive.command" "$FOLDER/"
cp "$ROOT/installer/Uninstall Arc Alive.command" "$FOLDER/"
cp "$ROOT/installer/READ ME FIRST.txt" "$FOLDER/"
chmod 755 "$FOLDER/Install Arc Alive.command" "$FOLDER/Uninstall Arc Alive.command"
cp "$ROOT/installer/common.sh" "$FOLDER/Payload/"
cp "$ROOT/apply.sh" "$ROOT/check-engine.sh" "$ROOT/signing-identity.sh" "$ROOT/config.default.json" "$ROOT/known-releases.txt" "$ROOT/pinned-release.txt" "$FOLDER/Payload/"
chmod 755 "$FOLDER/Payload/apply.sh" "$FOLDER/Payload/check-engine.sh" "$FOLDER/Payload/signing-identity.sh"
cp "$ROOT/build/ArcKeepAlive.dylib" "$FOLDER/Payload/"
cp "$ROOT/build/inject" "$ROOT/build/macho-scan" "$ROOT/build/keychain-grant" "$ROOT/build/app-swap" "$FOLDER/Payload/bin/"
chmod 755 "$FOLDER/Payload/bin/"* 
if [ -n "$ENGINE" ]; then
  mkdir -p "$FOLDER/Engine"
  ditto "$ENGINE" "$FOLDER/Engine/ArcCore.framework"
  (cd "$FOLDER/Engine/ArcCore.framework" && { find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | awk '{print $1}') > "$FOLDER/Engine/tree-sha256.txt"
fi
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
