#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/arc-publish-dry-run.XXXXXX")"
KEEP="${ARC_PUBLISH_TEST_KEEP:-0}"
cleanup() {
  status=$?
  if [ "$status" -eq 0 ] && [ "$KEEP" != 1 ]; then
    rm -rf "$WORK"
  else
    echo "test files kept at $WORK" >&2
  fi
}
trap cleanup EXIT

command -v gh >/dev/null 2>&1 || { echo "gh is required" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "python3 is required" >&2; exit 1; }
[ -f "$HOME/.arc-alive-release/release.ed25519.json" ] || { echo "release key file is missing" >&2; exit 1; }
[ -f "$HOME/.arc-alive-release/delegation.json" ] || { echo "delegation file is missing" >&2; exit 1; }

echo "preparing isolated distribution clone"
git clone --quiet https://github.com/AdamEXu/arc-alive.git "$WORK/dist"

PIPELINE="$WORK/pipeline/autorelease"
mkdir -p "$PIPELINE/lib" "$PIPELINE/gates"
cp "$ROOT/autorelease/publish.sh" "$PIPELINE/publish.sh"
cp "$ROOT/autorelease/verify-live.sh" "$PIPELINE/verify-live.sh"
cp "$ROOT/autorelease/rollback.sh" "$PIPELINE/rollback.sh"
cp "$ROOT/autorelease/lib/release-meta.sh" "$PIPELINE/lib/release-meta.sh"
printf '20-publish-test\n' > "$PIPELINE/gates/REQUIRED"

RUN_DIR="$WORK/run"
mkdir -p "$RUN_DIR/gates" "$RUN_DIR/assets"
python3 - "$WORK/dist/docs/update/v1/stable.json" "$RUN_DIR" <<'PY'
import base64, json, os, sys

manifest_path, run_dir = sys.argv[1:]
envelope = json.load(open(manifest_path))
payload = json.loads(base64.b64decode(envelope["payload"]))
release = payload["release"]
engine_serial = int(release["engine"])
engine = next(item for item in payload["engines"] if int(item["serial"]) == engine_serial)
asset = engine["asset"]
url = asset["urls"][0]
asset_name = url.rsplit("/", 1)[-1]
parts = release["id"].split(".")
next_id = f"{parts[0]}.{parts[1]}.{int(parts[2]) + 1}"
sequence = int(release["build"]) - 100000 + 1
notes = (
    "## What's new\n\n"
    f"- **Chromium security and stability update {engine['chromium']} -> {engine['chromium']}.** "
    "Dry-run fixture matching the current published engine. See the "
    "[Chrome Releases blog](https://chromereleases.googleblog.com/) for Chrome's release notes."
)
data = {
    "chromium_version": engine["chromium"],
    "previous_chromium_version": engine["chromium"],
    "milestone": engine["chromium"].split(".")[0],
    "chromium_hash": "dry-run-fixture",
    "target_time": "dry-run-fixture",
    "engine_serial": engine_serial,
    "engine_name": engine["name"],
    "previous_engine_serial": engine_serial,
    "previous_engine_name": engine["name"],
    "same_profile_as": engine.get("same_profile_as", []),
    "release_id": next_id,
    "release_sequence": sequence,
    "release_build": 100000 + sequence,
    "release_title": f"Arc Alive {next_id}",
    "runtime_serial": int(release["runtime"]),
    "runtime_version": next(item for item in payload["runtimes"] if int(item["serial"]) == int(release["runtime"]))["version"],
    "manifest_serial_minimum": int(payload["serial"]) + 1,
    "asset_name": asset_name,
    "asset_sha256": asset["sha256"],
    "asset_size": int(asset["size"]),
    "asset_url": url,
    "asset_path_in_run": f"assets/{asset_name}",
    "github_tag": f"engine-{engine_serial}",
    "github_release_name": f"Engine {engine_serial} (Chromium {engine['name']})",
    "github_release_body": "dry-run fixture",
    "notes_markdown": notes,
    "notes_url": f"https://arc.axu.dev/release-notes/{next_id}.html",
    "channels": ["beta", "stable"],
    "rollout_percent": 100,
    "cert_sha1": asset["signer"]["cert_sha1"],
}
with open(os.path.join(run_dir, "release.json"), "w") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
with open(os.path.join(run_dir, "engine.json"), "w") as handle:
    json.dump(engine, handle, indent=2, sort_keys=True)
    handle.write("\n")
print(json.dumps({"engine_tag": f"engine-{engine_serial}", "asset_name": asset_name, "sha256": asset["sha256"]}))
PY

FIXTURE="$(python3 - "$RUN_DIR/release.json" <<'PY'
import json, sys
data=json.load(open(sys.argv[1]))
print(json.dumps({"tag": data["github_tag"], "asset": data["asset_name"], "sha256": data["asset_sha256"]}))
PY
)"
TAG="$(jq -r '.tag' <<<"$FIXTURE")"
ASSET="$(jq -r '.asset' <<<"$FIXTURE")"
EXPECTED_SHA="$(jq -r '.sha256' <<<"$FIXTURE")"
CACHE_DIR="$HOME/.cache/arc-alive-autorelease-tests"
mkdir -p "$CACHE_DIR"
if [ ! -f "$CACHE_DIR/$ASSET" ]; then
  echo "downloading current engine asset $ASSET with gh"
  gh release download "$TAG" --repo AdamEXu/arc-alive --pattern "$ASSET" --dir "$CACHE_DIR"
fi
ACTUAL_SHA="$(shasum -a 256 "$CACHE_DIR/$ASSET" | awk '{print $1}')"
[ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] || { echo "downloaded fixture sha256 mismatch" >&2; exit 1; }
ln -f "$CACHE_DIR/$ASSET" "$RUN_DIR/assets/$ASSET" 2>/dev/null || cp "$CACHE_DIR/$ASSET" "$RUN_DIR/assets/$ASSET"
ln -f "$RUN_DIR/assets/$ASSET" "$RUN_DIR/engine-asset.zip" 2>/dev/null || cp "$RUN_DIR/assets/$ASSET" "$RUN_DIR/engine-asset.zip"
printf '%s\n' "$EXPECTED_SHA" > "$RUN_DIR/build-id"
printf '%s\n' "$EXPECTED_SHA" > "$RUN_DIR/gates/20-publish-test.pass"
python3 - "$RUN_DIR/target.json" "$RUN_DIR/release.json" <<'PY'
import json, sys
release=json.load(open(sys.argv[2]))
with open(sys.argv[1],"w") as handle:
    json.dump({"version": release["chromium_version"], "previous_version": release["previous_chromium_version"], "milestone": release["milestone"], "chromium_hash": release["chromium_hash"], "time": release["target_time"]}, handle)
    handle.write("\n")
PY

RELEASE_JSON_BEFORE="$(shasum -a 256 "$RUN_DIR/release.json")"
echo "running publish.sh --dry-run"
ARC_DIST_REPO="$WORK/dist" \
ARC_GH_REPO="AdamEXu/arc-alive" \
ARC_RELEASE_KEY_DIR="$HOME/.arc-alive-release" \
"$PIPELINE/publish.sh" "$RUN_DIR" --dry-run

OUTPUT="$RUN_DIR/dry-run-work/docs"
[ -f "$OUTPUT/update/v1/beta.json" ] || { echo "beta manifest missing" >&2; exit 1; }
[ -f "$OUTPUT/update/v1/stable.json" ] || { echo "stable manifest missing" >&2; exit 1; }
[ -f "$OUTPUT/update/v1/beta.payload.json" ] || { echo "beta payload sidecar missing" >&2; exit 1; }
[ -f "$OUTPUT/update/v1/stable.payload.json" ] || { echo "stable payload sidecar missing" >&2; exit 1; }
[ "$(shasum -a 256 "$RUN_DIR/release.json")" = "$RELEASE_JSON_BEFORE" ] || { echo "dry run modified release.json" >&2; exit 1; }
EFFECTIVE="$RUN_DIR/work/release.dry-run.json"
RELEASE_ID="$(jq -r '.release_id' "$EFFECTIVE")"
[ -f "$OUTPUT/release-notes/$RELEASE_ID.html" ] || { echo "release notes page missing" >&2; exit 1; }

for channel in beta stable; do
  "$WORK/dist/scripts/release-tool.sh" publish verify-envelope \
    --envelope "$OUTPUT/update/v1/$channel.json" \
    --channel "$channel" > "$WORK/verified-$channel.json" 2>"$WORK/verify-$channel.log"
done

python3 - "$OUTPUT" "$EFFECTIVE" "$EXPECTED_SHA" <<'PY'
import base64, json, sys
output, release_path, expected_sha = sys.argv[1:]
release_info=json.load(open(release_path))
for channel in ("beta","stable"):
    envelope=json.load(open(f"{output}/update/v1/{channel}.json"))
    payload=json.loads(base64.b64decode(envelope["payload"]))
    assert payload["channel"] == channel
    assert payload["release"]["id"] == release_info["release_id"]
    assert int(payload["release"]["engine"]) == int(release_info["engine_serial"])
    assert int(payload["release"]["build"]) == int(release_info["release_build"])
    engine=next(item for item in payload["engines"] if int(item["serial"]) == int(release_info["engine_serial"]))
    assert engine["asset"]["sha256"] == expected_sha
    assert engine["asset"]["urls"] == [release_info["asset_url"]]
print("generated manifests verify and reference the expected engine asset")
PY

if [ -n "$(git -C "$WORK/dist" status --porcelain)" ]; then
  echo "dry run modified the distribution checkout" >&2
  exit 1
fi

echo "publish dry-run test passed"
