#!/bin/bash
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: autorelease/package-engine.sh RUN_DIR" >&2
  exit 2
fi
RUN_DIR="$(cd "$1" && pwd)"
PIPELINE_ROOT="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/release-meta.sh
source "$PIPELINE_ROOT/lib/release-meta.sh"
if [ -f "$PIPELINE_ROOT/lib/common.sh" ]; then
  # shellcheck source=lib/common.sh
  source "$PIPELINE_ROOT/lib/common.sh"
elif [ -f "$HOME/.arc-autorelease/config.env" ]; then
  # shellcheck source=/dev/null
  source "$HOME/.arc-autorelease/config.env"
fi
if [ -n "${ARC_DEVELOPER_DIR:-}" ]; then
  export DEVELOPER_DIR="$ARC_DEVELOPER_DIR"
fi

fail() {
  echo "error: $*" >&2
  exit 1
}

require_var() {
  local name="$1"
  [ -n "${!name:-}" ] || fail "$name is not set"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

require_var ARC_ENGINE_REPO
require_var ARC_DIST_REPO
require_var ARC_GH_REPO
require_var ARC_SIGN_KEYCHAIN
require_var ARC_SIGN_KEYCHAIN_PASS_FILE
require_var ARC_SIGN_IDENTITY
require_command python3
require_command jq
require_command gh
require_command codesign
require_command security

mkdir -p "$RUN_DIR/logs"
LOG="$RUN_DIR/logs/package-engine.log"
log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG"
}

json_field() {
  jq -r "$2" "$1"
}

TARGET_JSON="$RUN_DIR/target.json"
[ -f "$TARGET_JSON" ] || fail "target.json is missing in $RUN_DIR"
TARGET_VERSION="$(json_field "$TARGET_JSON" '.version // empty')"
MILESTONE="$(json_field "$TARGET_JSON" '.milestone // empty')"
CHROMIUM_HASH="$(json_field "$TARGET_JSON" '.chromium_hash // empty')"
TARGET_TIME="$(json_field "$TARGET_JSON" '.time // empty')"
[ -n "$TARGET_VERSION" ] || fail "target.json has no version"
[ -n "$MILESTONE" ] || MILESTONE="${TARGET_VERSION%%.*}"
[ "$MILESTONE" = "${TARGET_VERSION%%.*}" ] || fail "target milestone $MILESTONE does not match version $TARGET_VERSION"

complete_package_present() {
  [ -f "$RUN_DIR/engine-asset.zip" ] && [ -f "$RUN_DIR/engine.json" ] && [ -f "$RUN_DIR/build-id" ] && [ -f "$RUN_DIR/release.json" ] || return 1
  local recorded actual metadata_sha
  recorded="$(tr -d '[:space:]' < "$RUN_DIR/build-id")"
  actual="$(shasum -a 256 "$RUN_DIR/engine-asset.zip" | awk '{print $1}')"
  metadata_sha="$(json_field "$RUN_DIR/engine.json" '.asset.sha256 // empty')"
  [ -n "$recorded" ] && [ "$recorded" = "$actual" ] && [ "$recorded" = "$metadata_sha" ]
}

if complete_package_present; then
  existing_target="$(json_field "$RUN_DIR/release.json" '.chromium_version // empty')"
  [ "$existing_target" = "$TARGET_VERSION" ] || fail "existing package is for Chromium $existing_target, not $TARGET_VERSION"
  log "engine package already present and verified"
  exit 0
fi

# The release certificate is self-signed and deliberately not trusted on Side B
# (adding trust needs an interactive authorization), so find-identity -v never
# lists it. The 22-codesign gate pins the leaf to the published signer instead.
CERT_LINE="$(security find-identity -p codesigning "$ARC_SIGN_KEYCHAIN" 2>/dev/null | awk -v name="\"$ARC_SIGN_IDENTITY\"" '/Valid identities only/ { exit } index($0, name) { print; exit }')"
[ -n "$CERT_LINE" ] || fail "signing identity $ARC_SIGN_IDENTITY not found in $ARC_SIGN_KEYCHAIN"
case "$CERT_LINE" in
  *'"') ;;
  *'" (CSSMERR_TP_NOT_TRUSTED)') ;;
  *) fail "signing identity $ARC_SIGN_IDENTITY is unusable: $CERT_LINE" ;;
esac
CERT_SHA1="$(printf '%s\n' "$CERT_LINE" | sed -E 's/^ *[0-9]+\) +([0-9A-Fa-f]{40}).*/\1/' | tr '[:upper:]' '[:lower:]')"
printf '%s' "$CERT_SHA1" | grep -Eq '^[0-9a-f]{40}$' || fail "could not parse the signing certificate SHA-1"

DIST_ORIGIN_DIR="$RUN_DIR/work/dist-origin-main"
rm -rf "$DIST_ORIGIN_DIR"
mkdir -p "$DIST_ORIGIN_DIR"
log "fetching $ARC_DIST_REPO to compute release serials from origin/main"
git -C "$ARC_DIST_REPO" fetch origin >> "$LOG" 2>&1 || fail "git fetch of $ARC_DIST_REPO failed"
git -C "$ARC_DIST_REPO" rev-parse --verify --quiet "origin/main^{commit}" >/dev/null || fail "origin/main is missing in $ARC_DIST_REPO"
DIST_STABLE="$DIST_ORIGIN_DIR/stable.json"
DIST_BETA="$DIST_ORIGIN_DIR/beta.json"
git -C "$ARC_DIST_REPO" show "origin/main:docs/update/v1/stable.json" > "$DIST_STABLE" || fail "published stable manifest is missing at origin/main"
git -C "$ARC_DIST_REPO" show "origin/main:docs/update/v1/beta.json" > "$DIST_BETA" || fail "published beta manifest is missing at origin/main"

MANIFEST_INFO="$(python3 - "$DIST_STABLE" "$DIST_BETA" <<'PY'
import base64, json, sys

def load(path):
    envelope = json.load(open(path))
    payload = json.loads(base64.b64decode(envelope["payload"]))
    release = payload["release"]
    engine_serial = int(release["engine"])
    engine = next(item for item in payload["engines"] if int(item["serial"]) == engine_serial)
    runtime_serial = int(release["runtime"])
    runtime = next(item for item in payload["runtimes"] if int(item["serial"]) == runtime_serial)
    return {
        "release_id": release["id"],
        "build": int(release["build"]),
        "engine": engine_serial,
        "engine_name": engine["name"],
        "engine_chromium": engine["chromium"],
        "same_profile_as": [int(x) for x in engine.get("same_profile_as", [])],
        "engine_serials": [int(x["serial"]) for x in payload["engines"]],
        "runtime": runtime_serial,
        "runtime_version": runtime["version"],
        "manifest_serial": int(payload["serial"]),
    }

stable = load(sys.argv[1])
beta = load(sys.argv[2])
print(json.dumps({"stable": stable, "beta": beta}, sort_keys=True))
PY
)"

STABLE_RUNTIME="$(jq -r '.stable.runtime' <<<"$MANIFEST_INFO")"
BETA_RUNTIME="$(jq -r '.beta.runtime' <<<"$MANIFEST_INFO")"
CHANNELS_CSV="beta,stable"
if [ "$STABLE_RUNTIME" != "$BETA_RUNTIME" ]; then
  CHANNELS_CSV="stable"
  log "beta runtime $BETA_RUNTIME differs from stable runtime $STABLE_RUNTIME; this engine update targets stable only and leaves beta unchanged"
fi
RUNTIME_VERSION="$(jq -r '.stable.runtime_version' <<<"$MANIFEST_INFO")"
CURRENT_ENGINE_SERIAL="$(jq -r '.stable.engine' <<<"$MANIFEST_INFO")"
CURRENT_ENGINE_NAME="$(jq -r '.stable.engine_name' <<<"$MANIFEST_INFO")"
CURRENT_ENGINE_CHROMIUM="$(jq -r '.stable.engine_chromium' <<<"$MANIFEST_INFO")"
CURRENT_MANIFEST_SERIAL="$(jq -r '.stable.manifest_serial' <<<"$MANIFEST_INFO")"
STABLE_BUILD="$(jq -r '.stable.build' <<<"$MANIFEST_INFO")"
BETA_BUILD="$(jq -r '.beta.build' <<<"$MANIFEST_INFO")"

if [ -f "$RUN_DIR/release.json" ]; then
  ENGINE_SERIAL="$(json_field "$RUN_DIR/release.json" '.engine_serial // empty')"
  ENGINE_NAME="$(json_field "$RUN_DIR/release.json" '.engine_name // empty')"
  RELEASE_ID="$(json_field "$RUN_DIR/release.json" '.release_id // empty')"
  RELEASE_SEQUENCE="$(json_field "$RUN_DIR/release.json" '.release_sequence // empty')"
  RELEASE_BUILD="$(json_field "$RUN_DIR/release.json" '.release_build // empty')"
  SAME_PROFILE_CSV="$(jq -r '.same_profile_as | join(",")' "$RUN_DIR/release.json")"
  [ -n "$ENGINE_SERIAL" ] && [ -n "$ENGINE_NAME" ] && [ -n "$RELEASE_ID" ] || fail "existing release.json is incomplete"
else
  NOW_EPOCH="$(date +%s)"
  HIGHEST_ENGINE_SERIAL="$CURRENT_ENGINE_SERIAL"
  while IFS= read -r serial; do
    [ -n "$serial" ] && [ "$serial" -gt "$HIGHEST_ENGINE_SERIAL" ] && HIGHEST_ENGINE_SERIAL="$serial"
  done < <(jq -r '.stable.engine_serials[]' <<<"$MANIFEST_INFO")
  while IFS= read -r tag; do
    serial="${tag#engine-}"
    if printf '%s' "$serial" | grep -Eq '^[0-9]+$' && [ "$serial" -gt "$HIGHEST_ENGINE_SERIAL" ]; then
      HIGHEST_ENGINE_SERIAL="$serial"
    fi
  done < <(gh release list --repo "$ARC_GH_REPO" --limit 100 --json tagName --jq '.[].tagName' | grep '^engine-' || true)
  ENGINE_SERIAL="$(release_meta_next_engine_serial "$NOW_EPOCH" "$HIGHEST_ENGINE_SERIAL")"

  SCAN_FILE="$RUN_DIR/logs/engine-revision-scan.txt"
  : > "$SCAN_FILE"
  if git -C "$ARC_ENGINE_REPO" rev-parse --git-dir >/dev/null 2>&1; then
    git -C "$ARC_ENGINE_REPO" log --all --format=%B >> "$SCAN_FILE" 2>/dev/null || true
  fi
  for notes_file in "$ARC_ENGINE_REPO/RELEASE-NOTES.md" "$ARC_ENGINE_REPO/out/dist/RELEASE-NOTES.md"; do
    if [ -f "$notes_file" ]; then
      cat "$notes_file" >> "$SCAN_FILE"
    fi
  done
  printf '%s\n' "$CURRENT_ENGINE_NAME" >> "$SCAN_FILE"
  ENGINE_REVISION="$(release_meta_next_engine_revision "$MILESTONE" < "$SCAN_FILE")"
  ENGINE_NAME="$(release_meta_engine_name "$TARGET_VERSION" "$ENGINE_REVISION")"

  RELEASE_IDS=()
  while IFS= read -r notes_file; do
    case "$notes_file" in
      *.html) RELEASE_IDS+=("$(basename "$notes_file" .html)") ;;
    esac
  done < <(git -C "$ARC_DIST_REPO" ls-tree --name-only origin/main docs/release-notes/)
  RELEASE_IDS+=("$(jq -r '.stable.release_id' <<<"$MANIFEST_INFO")" "$(jq -r '.beta.release_id' <<<"$MANIFEST_INFO")")
  RELEASE_ID="$(release_meta_next_release_id "$NOW_EPOCH" "${RELEASE_IDS[@]}")"
  RELEASE_SEQUENCE="$(release_meta_next_release_sequence "$STABLE_BUILD" "$BETA_BUILD")"
  RELEASE_BUILD="$(release_meta_build_for_sequence "$RELEASE_SEQUENCE")"

  SAME_PROFILE=()
  if [ "${CURRENT_ENGINE_CHROMIUM%%.*}" = "$MILESTONE" ]; then
    SAME_PROFILE+=("$CURRENT_ENGINE_SERIAL")
    while IFS= read -r serial; do
      [ -n "$serial" ] && SAME_PROFILE+=("$serial")
    done < <(jq -r '.stable.same_profile_as[]' <<<"$MANIFEST_INFO")
  fi
  SAME_PROFILE_CSV="$(printf '%s\n' "${SAME_PROFILE[@]}" 2>/dev/null | awk 'NF && !seen[$1]++' | paste -sd, -)"
  [ -n "$SAME_PROFILE_CSV" ] || SAME_PROFILE_CSV=""
fi

FRAMEWORK="${ARC_ENGINE_FRAMEWORK:-}"
if [ -z "$FRAMEWORK" ]; then
  if [ -d "$ARC_ENGINE_REPO/out/dist/ArcCore.framework" ]; then
    FRAMEWORK="$ARC_ENGINE_REPO/out/dist/ArcCore.framework"
  else
    best_revision=-1
    best_path=""
    for candidate in "$ARC_ENGINE_REPO"/out/dist-"$TARGET_VERSION"-r*/ArcCore.framework; do
      [ -d "$candidate" ] || continue
      parent="$(basename "$(dirname "$candidate")")"
      revision="${parent##*-r}"
      if printf '%s' "$revision" | grep -Eq '^[0-9]+$' && [ "$revision" -gt "$best_revision" ]; then
        best_revision="$revision"
        best_path="$candidate"
      fi
    done
    FRAMEWORK="$best_path"
  fi
fi
[ -n "$FRAMEWORK" ] && [ -d "$FRAMEWORK" ] || fail "ArcCore.framework was not found under $ARC_ENGINE_REPO/out/dist"
FRAMEWORK_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$FRAMEWORK/Versions/A/Resources/Info.plist" 2>/dev/null || true)"
[ "$FRAMEWORK_VERSION" = "$TARGET_VERSION" ] || fail "framework Chromium version $FRAMEWORK_VERSION does not match target $TARGET_VERSION"

log "re-signing $FRAMEWORK with $ARC_SIGN_IDENTITY ($CERT_SHA1)"
lock_signing_keychain() {
  security lock-keychain "$ARC_SIGN_KEYCHAIN" >/dev/null 2>&1 || true
}
trap lock_signing_keychain EXIT
KEYCHAIN_PASSWORD="$(cat "$ARC_SIGN_KEYCHAIN_PASS_FILE")"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$ARC_SIGN_KEYCHAIN"
unset KEYCHAIN_PASSWORD
python3 - "$FRAMEWORK" "$CERT_SHA1" "$ARC_SIGN_KEYCHAIN" >> "$LOG" 2>&1 <<'PY'
import os, subprocess, sys, tempfile

framework, identity, keychain = sys.argv[1:]
magics = {
    bytes.fromhex("cefaedfe"), bytes.fromhex("cffaedfe"),
    bytes.fromhex("feedface"), bytes.fromhex("feedfacf"),
    bytes.fromhex("cafebabe"), bytes.fromhex("cafebabf"),
    bytes.fromhex("bebafeca"), bytes.fromhex("bfbafeca"),
}

def is_macho(path):
    try:
        with open(path, "rb") as handle:
            return handle.read(4) in magics
    except OSError:
        return False

def depth(path):
    return path.count(os.sep)

def entitlements(path, directory, index):
    output = os.path.join(directory, f"entitlements-{index}.plist")
    result = subprocess.run(
        ["codesign", "-d", "--entitlements", output, "--xml", path],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
        timeout=120,
    )
    if result.returncode == 0 and os.path.isfile(output) and os.path.getsize(output) > 0:
        return output
    try:
        os.unlink(output)
    except OSError:
        pass
    return None

def sign(path, entitlements_path=None):
    command = [
        "codesign", "--force", "--sign", identity,
        "--keychain", keychain, "--timestamp=none",
    ]
    if entitlements_path:
        command.extend(["--entitlements", entitlements_path])
    command.append(path)
    subprocess.run(command, check=True, stdin=subprocess.DEVNULL, timeout=600)

files = []
apps = []
for root, directories, names in os.walk(framework):
    for directory in directories:
        path = os.path.join(root, directory)
        if directory.endswith(".app"):
            apps.append(path)
    for name in names:
        path = os.path.join(root, name)
        if os.path.isfile(path) and not os.path.islink(path) and is_macho(path):
            files.append(path)
files.sort(key=depth, reverse=True)
apps.sort(key=depth, reverse=True)

with tempfile.TemporaryDirectory() as temporary:
    app_entitlements = {}
    file_entitlements = {}
    for index, path in enumerate(apps):
        value = entitlements(path, temporary, index)
        if value:
            app_entitlements[path] = value
    offset = len(apps)
    for index, path in enumerate(files):
        value = entitlements(path, temporary, offset + index)
        if value:
            file_entitlements[path] = value
    framework_entitlements = entitlements(framework, temporary, offset + len(files))
    for path in files:
        sign(path, file_entitlements.get(path))
    for path in apps:
        sign(path, app_entitlements.get(path))
    sign(framework, framework_entitlements)
subprocess.run(["codesign", "--verify", "--deep", "--strict", framework], check=True, timeout=1800)
print(f"re-signed {len(files)} Mach-O files, {len(apps)} app bundles and the framework")
PY
lock_signing_keychain
trap - EXIT

log "building macho-scan for compatibility checks"
make -C "$ARC_DIST_REPO" build/macho-scan >> "$LOG" 2>&1

ARCHIVE_DIR="${ARC_ARC_ARCHIVE:-${ARC_T9:-/Volumes/T9}/arc-archive/releases}"
ARC_BINARIES="${ARC_ARC_BINARIES:-$HOME/.arc-autorelease/arc-binaries}"
verified_arc_binaries() {
  python3 -I - "$ARC_DIST_REPO/known-releases.txt" "$ARC_BINARIES" <<'PY'
import hashlib, os, sys
known, directory = sys.argv[1:]
paths = []
for line in open(known):
    fields = line.split()
    if not fields:
        continue
    _version, build, expected = fields
    path = os.path.join(directory, f"Arc-{build}")
    try:
        with open(path, "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()
    except OSError:
        raise SystemExit(1)
    if digest != expected:
        raise SystemExit(1)
    paths.append(path)
print("\n".join(paths))
PY
}
if ! ARC_BINARY_LIST="$(verified_arc_binaries)"; then
  [ -d "$ARCHIVE_DIR" ] || fail "verified Arc binaries are missing from $ARC_BINARIES and there is no Arc release archive at $ARCHIVE_DIR"
  log "extracting verified archived Arc binaries into $ARC_BINARIES"
  mkdir -p "$ARC_BINARIES"
  "$ARC_DIST_REPO/scripts/fetch-arc-binaries.sh" --archive-dir "$ARCHIVE_DIR" --output-dir "$ARC_BINARIES" >> "$LOG" 2>&1
  ARC_BINARY_LIST="$(verified_arc_binaries)" || fail "Arc binaries in $ARC_BINARIES do not match known-releases.txt"
fi

PACKAGE_DIR="$RUN_DIR/package/engine-$ENGINE_SERIAL"
ASSET_NAME="ArcCore-$ENGINE_NAME-arm64.zip"
rm -f "${PACKAGE_DIR:?}/${ASSET_NAME:?}" "${PACKAGE_DIR:?}/engine.json"
mkdir -p "$PACKAGE_DIR"
package_args=(
  --framework "$FRAMEWORK"
  --output-dir "$PACKAGE_DIR"
  --serial "$ENGINE_SERIAL"
  --name "$ENGINE_NAME"
  --chromium "$TARGET_VERSION"
  --arch arm64
  --min-macos 12.0
  --runtime-min 1
  --shell-format 2
  --cert-sha1 "$CERT_SHA1"
  --check-engine-script "$ARC_DIST_REPO/check-engine.sh"
)
if [ -n "$SAME_PROFILE_CSV" ]; then
  package_args+=(--same-profile-as "$SAME_PROFILE_CSV")
fi
while IFS= read -r binary; do
  package_args+=(--arc-binary "$binary")
done <<<"$ARC_BINARY_LIST"

log "packaging engine $ENGINE_SERIAL as $ENGINE_NAME"
"$ARC_DIST_REPO/scripts/make-engine-asset.sh" "${package_args[@]}" >> "$LOG" 2>&1
[ -f "$PACKAGE_DIR/$ASSET_NAME" ] || fail "packager did not write $ASSET_NAME"
[ -f "$PACKAGE_DIR/engine.json" ] || fail "packager did not write engine.json"
ln -f "$PACKAGE_DIR/$ASSET_NAME" "$RUN_DIR/engine-asset.zip" 2>/dev/null || cp "$PACKAGE_DIR/$ASSET_NAME" "$RUN_DIR/engine-asset.zip"
cp "$PACKAGE_DIR/engine.json" "$RUN_DIR/engine.json"
ASSET_SHA256="$(shasum -a 256 "$RUN_DIR/engine-asset.zip" | awk '{print $1}')"
METADATA_SHA256="$(json_field "$RUN_DIR/engine.json" '.asset.sha256 // empty')"
[ "$ASSET_SHA256" = "$METADATA_SHA256" ] || fail "packaged asset hash does not match engine.json"
printf '%s\n' "$ASSET_SHA256" > "$RUN_DIR/build-id"

mkdir -p "$RUN_DIR/assets"
ln -f "$RUN_DIR/engine-asset.zip" "$RUN_DIR/assets/$ASSET_NAME" 2>/dev/null || cp "$RUN_DIR/engine-asset.zip" "$RUN_DIR/assets/$ASSET_NAME"

NOTES_MARKDOWN="## What's new"
if [ "$CURRENT_ENGINE_CHROMIUM" != "$TARGET_VERSION" ]; then
  NOTES_MARKDOWN="$NOTES_MARKDOWN

- **Chromium security and stability update $CURRENT_ENGINE_CHROMIUM -> $TARGET_VERSION.** Arc Alive matches the latest Chrome stable. See the [Chrome Releases blog](https://chromereleases.googleblog.com/) for Chrome's release notes."
fi
if [ -f "$RUN_DIR/ublock-update.json" ]; then
  UBO_FROM="$(jq -r '.from // empty' "$RUN_DIR/ublock-update.json")"
  UBO_TO="$(jq -r '.to // empty' "$RUN_DIR/ublock-update.json")"
  if [ -n "$UBO_FROM" ] && [ -n "$UBO_TO" ] && [ "$UBO_FROM" != "$UBO_TO" ]; then
    NOTES_MARKDOWN="$NOTES_MARKDOWN

- **uBlock Origin $UBO_FROM -> $UBO_TO.** The bundled blocker is updated from its official GitHub release; the Chromium zip is SHA-256 checked and its manifest version is verified."
  fi
fi
if [ "$NOTES_MARKDOWN" = "## What's new" ]; then
  NOTES_MARKDOWN="$NOTES_MARKDOWN

- **Engine update.** Arc Alive rebuilt the browser engine for Chromium $TARGET_VERSION."
fi
export ARC_META_TARGET_VERSION="$TARGET_VERSION"
export ARC_META_PREVIOUS_VERSION="$CURRENT_ENGINE_CHROMIUM"
export ARC_META_MILESTONE="$MILESTONE"
export ARC_META_CHROMIUM_HASH="$CHROMIUM_HASH"
export ARC_META_TARGET_TIME="$TARGET_TIME"
export ARC_META_ENGINE_SERIAL="$ENGINE_SERIAL"
export ARC_META_ENGINE_NAME="$ENGINE_NAME"
export ARC_META_RELEASE_ID="$RELEASE_ID"
export ARC_META_RELEASE_SEQUENCE="$RELEASE_SEQUENCE"
export ARC_META_RELEASE_BUILD="$RELEASE_BUILD"
export ARC_META_RUNTIME_SERIAL="$STABLE_RUNTIME"
export ARC_META_CHANNELS_CSV="$CHANNELS_CSV"
export ARC_META_RUNTIME_VERSION="$RUNTIME_VERSION"
export ARC_META_CURRENT_ENGINE_SERIAL="$CURRENT_ENGINE_SERIAL"
export ARC_META_CURRENT_ENGINE_NAME="$CURRENT_ENGINE_NAME"
export ARC_META_SAME_PROFILE_CSV="$SAME_PROFILE_CSV"
export ARC_META_ASSET_NAME="$ASSET_NAME"
export ARC_META_ASSET_SHA256="$ASSET_SHA256"
export ARC_META_CERT_SHA1="$CERT_SHA1"
export ARC_META_GH_REPO="$ARC_GH_REPO"
export ARC_META_NOTES_MARKDOWN="$NOTES_MARKDOWN"
MANIFEST_SERIAL_MINIMUM="$(release_meta_next_manifest_serial "$(date +%s)" "$CURRENT_MANIFEST_SERIAL")"
export ARC_META_MANIFEST_SERIAL_MINIMUM="$MANIFEST_SERIAL_MINIMUM"
python3 - "$RUN_DIR/release.json" <<'PY'
import json, os, sys

def env(name):
    value = os.environ.get(name, "")
    if not value:
        raise SystemExit(f"missing metadata value {name}")
    return value

same_profile = [int(value) for value in os.environ.get("ARC_META_SAME_PROFILE_CSV", "").split(",") if value]
asset_name = env("ARC_META_ASSET_NAME")
engine_serial = int(env("ARC_META_ENGINE_SERIAL"))
release_id = env("ARC_META_RELEASE_ID")
asset_url = f"https://github.com/{env('ARC_META_GH_REPO')}/releases/download/engine-{engine_serial}/{asset_name}"
asset_size = os.path.getsize(os.path.join(os.path.dirname(sys.argv[1]), "engine-asset.zip"))
body = (
    f"Arc Alive engine asset: ArcCore.framework, Chromium {env('ARC_META_TARGET_VERSION')}, arm64, "
    f"engine serial {engine_serial}. Signed with the Arc Alive Release Signing certificate "
    f"(SHA-1 {env('ARC_META_CERT_SHA1')}). SHA-256 {env('ARC_META_ASSET_SHA256')}, {asset_size} bytes. "
    "Installed and verified by the Arc Alive updater; not meant for manual download."
)
data = {
    "chromium_version": env("ARC_META_TARGET_VERSION"),
    "previous_chromium_version": env("ARC_META_PREVIOUS_VERSION"),
    "milestone": env("ARC_META_MILESTONE"),
    "chromium_hash": env("ARC_META_CHROMIUM_HASH"),
    "target_time": env("ARC_META_TARGET_TIME"),
    "engine_serial": engine_serial,
    "engine_name": env("ARC_META_ENGINE_NAME"),
    "previous_engine_serial": int(env("ARC_META_CURRENT_ENGINE_SERIAL")),
    "previous_engine_name": env("ARC_META_CURRENT_ENGINE_NAME"),
    "same_profile_as": same_profile,
    "release_id": release_id,
    "release_sequence": int(env("ARC_META_RELEASE_SEQUENCE")),
    "release_build": int(env("ARC_META_RELEASE_BUILD")),
    "release_title": f"Arc Alive {release_id}",
    "runtime_serial": int(env("ARC_META_RUNTIME_SERIAL")),
    "runtime_version": env("ARC_META_RUNTIME_VERSION"),
    "manifest_serial_minimum": int(env("ARC_META_MANIFEST_SERIAL_MINIMUM")),
    "asset_name": asset_name,
    "asset_sha256": env("ARC_META_ASSET_SHA256"),
    "asset_size": asset_size,
    "asset_url": asset_url,
    "asset_path_in_run": f"assets/{asset_name}",
    "github_tag": f"engine-{engine_serial}",
    "github_release_name": f"Engine {engine_serial} (Chromium {env('ARC_META_ENGINE_NAME')})",
    "github_release_body": body,
    "notes_markdown": env("ARC_META_NOTES_MARKDOWN"),
    "notes_url": f"https://arc.axu.dev/release-notes/{release_id}.html",
    "channels": env("ARC_META_CHANNELS_CSV").split(","),
    "rollout_percent": 100,
    "cert_sha1": env("ARC_META_CERT_SHA1"),
}
temporary = sys.argv[1] + ".tmp"
with open(temporary, "w") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
os.replace(temporary, sys.argv[1])
PY

log "packaged engine serial $ENGINE_SERIAL, release $RELEASE_ID, sha256 $ASSET_SHA256"
