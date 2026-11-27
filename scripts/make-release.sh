#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT:-$ROOT/dist/Arc Alive Installer.zip}"
SEED_MANIFEST="${SEED_MANIFEST:-}"
RUNTIME_ZIP="${RUNTIME_ZIP:-}"
STAGE="$ROOT/build/release-stage"
FOLDER="$STAGE/Arc Alive Installer"

usage() {
  echo "usage: SEED_MANIFEST=/path/to/stable.json RUNTIME_ZIP=/path/to/ArcAliveRuntime-V-N.zip scripts/make-release.sh" >&2
  echo "       RUNTIME_ZIP is the runtime asset the seed manifest names; it becomes Payload/ unchanged." >&2
  exit 2
}
[ $# -eq 0 ] || usage
[ -f "$SEED_MANIFEST" ] || usage
[ -f "$RUNTIME_ZIP" ] || usage

echo "[*] Assembling installer folder"
rm -rf "$STAGE"
mkdir -p "$FOLDER"
cp "$ROOT/installer/Install Arc Alive.command" "$FOLDER/"
cp "$ROOT/installer/Uninstall Arc Alive.command" "$FOLDER/"
cp "$ROOT/installer/READ ME FIRST.txt" "$FOLDER/"
chmod 755 "$FOLDER/Install Arc Alive.command" "$FOLDER/Uninstall Arc Alive.command"
cp "$ROOT/installer/common.sh" "$FOLDER/"
cp "$SEED_MANIFEST" "$FOLDER/seed-manifest.json"
ditto -x -k --noqtn "$RUNTIME_ZIP" "$FOLDER/Payload"
for required in apply.sh check-engine.sh signing-identity.sh config.default.json known-releases.txt pinned-release.txt \
  ArcKeepAlive.dylib runtime.json bin/arc-alive-update store-root.txt bin/inject bin/macho-scan bin/keychain-grant bin/app-swap \
  bin/arc-alive-import licenses/SQLCipher-LICENSE.md; do
  [ -e "$FOLDER/Payload/$required" ] || { echo "error: $RUNTIME_ZIP has no $required" >&2; exit 1; }
done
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
