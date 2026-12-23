#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT:-$ROOT/dist/Arc-Alive-Installer.zip}"
SEED_MANIFEST="${SEED_MANIFEST:-}"
RUNTIME_ZIP="${RUNTIME_ZIP:-}"
INSTALLER_TAG="${INSTALLER_TAG:-}"
INSTALL_SCRIPT_OUT="${INSTALL_SCRIPT_OUT:-$ROOT/docs/install}"
STAGE="$ROOT/build/release-stage"
FOLDER="$STAGE/Arc Alive Installer"

usage() {
  echo "usage: INSTALLER_TAG=installer-V SEED_MANIFEST=/path/to/stable.json RUNTIME_ZIP=/path/to/ArcAliveRuntime-V-N.zip scripts/make-installer.sh" >&2
  echo "       RUNTIME_ZIP is the runtime asset the seed manifest names; it becomes Payload/ unchanged." >&2
  echo "       INSTALLER_TAG is the GitHub release the zip will be uploaded to; docs/install is written for it." >&2
  exit 2
}
[ $# -eq 0 ] || usage
[ -f "$SEED_MANIFEST" ] || usage
[ -f "$RUNTIME_ZIP" ] || usage
[ -n "${STAGE_ONLY:-}" ] || [[ "$INSTALLER_TAG" =~ ^installer-[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage

echo "[*] Checking the runtime zip against the seed manifest"
python3 -I - "$SEED_MANIFEST" "$RUNTIME_ZIP" <<'PY' || exit 1
import base64, hashlib, json, os, sys, zipfile
envelope_path, zip_path = sys.argv[1], sys.argv[2]
try:
    envelope = json.load(open(envelope_path, "rb"))
    payload = json.loads(base64.b64decode(envelope["payload"], validate=True))
    serial = payload["release"]["runtime"]
    asset = next(entry["asset"] for entry in payload["runtimes"] if entry["serial"] == serial)
    engine = next(entry for entry in payload["engines"] if entry["serial"] == payload["release"]["engine"])
    arc_builds = engine["requires"]["arc_builds"]
except Exception as error:
    sys.exit(f"error: {envelope_path} is not a signed manifest envelope naming a runtime and an engine: {error}")
digest = hashlib.sha256()
with open(zip_path, "rb") as handle:
    for block in iter(lambda: handle.read(1 << 20), b""):
        digest.update(block)
size = os.path.getsize(zip_path)
if size != asset["size"] or digest.hexdigest() != asset["sha256"]:
    sys.exit(f"error: {zip_path} is not runtime {serial} of the seed manifest "
             f"(size {size}, sha256 {digest.hexdigest()}; manifest has {asset['size']}, {asset['sha256']})")
with zipfile.ZipFile(zip_path) as runtime:
    pin = dict(line.split(None, 1) for line in runtime.read("pinned-release.txt").decode().splitlines() if line.strip())
if int(pin["build"]) not in arc_builds:
    sys.exit(f"error: engine {engine['serial']} of the seed manifest does not list the pinned Arc build {pin['build']} "
             "in arc_builds, so every new install would fail")
PY

echo "[*] Assembling installer folder"
rm -rf "$STAGE"
mkdir -p "$FOLDER"
cp "$ROOT/installer/Install Arc Alive.command" "$FOLDER/"
cp "$ROOT/installer/Uninstall Arc Alive.command" "$FOLDER/"
cp "$ROOT/installer/READ ME FIRST.txt" "$FOLDER/"
chmod 755 "$FOLDER/Install Arc Alive.command" "$FOLDER/Uninstall Arc Alive.command"
ditto -x -k --noqtn "$RUNTIME_ZIP" "$FOLDER/Payload"
mkdir -p "$FOLDER/.installer"
cp "$ROOT/installer/common.sh" "$FOLDER/.installer/common.sh"
cp "$SEED_MANIFEST" "$FOLDER/.installer/seed-manifest.json"
for required in apply.sh check-engine.sh signing-identity.sh config.default.json known-releases.txt pinned-release.txt \
  ArcKeepAlive.dylib runtime.json bin/arc-alive-update store-root.txt bin/inject bin/macho-scan bin/keychain-grant bin/app-swap \
  bin/arc-alive-import licenses/SQLCipher-LICENSE.md; do
  [ -e "$FOLDER/Payload/$required" ] || { echo "error: $RUNTIME_ZIP has no $required" >&2; exit 1; }
done
"$ROOT/updater/scripts/check-release-binary.sh" "$FOLDER/Payload/bin/arc-alive-update"
"$ROOT/updater/scripts/check-release-binary.sh" "$FOLDER/Payload/ArcKeepAlive.dylib"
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
"$ROOT/scripts/make-install-script.sh" --tag "$INSTALLER_TAG" --zip "$OUT" --output "$INSTALL_SCRIPT_OUT"
echo "[*] Done: $OUT"
