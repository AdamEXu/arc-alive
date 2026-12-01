#!/bin/bash
set -euo pipefail

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "usage: autorelease/publish.sh RUN_DIR [--dry-run]" >&2
  exit 2
fi
RUN_DIR="$(cd "$1" && pwd)"
DRY_RUN=0
if [ "${2:-}" = "--dry-run" ]; then
  DRY_RUN=1
elif [ $# -eq 2 ]; then
  echo "usage: autorelease/publish.sh RUN_DIR [--dry-run]" >&2
  exit 2
fi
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

refuse() {
  echo "error: $*" >&2
  exit 2
}

require_var() {
  local name="$1"
  [ -n "${!name:-}" ] || fail "$name is not set"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

require_var ARC_DIST_REPO
require_var ARC_GH_REPO
require_var ARC_RELEASE_KEY_DIR
require_command python3
require_command jq
require_command git
require_command gh
require_command curl

mkdir -p "$RUN_DIR/logs"
LOG="$RUN_DIR/logs/publish.log"
log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG"
}

release_field() {
  jq -r --arg key "$1" '.[$key] // empty' "$RUN_DIR/release.json"
}

[ -f "$RUN_DIR/release.json" ] || fail "release.json is missing; run package-engine.sh first"
[ -f "$RUN_DIR/build-id" ] || fail "build-id is missing; run package-engine.sh first"
BUILD_ID="$(tr -d '[:space:]' < "$RUN_DIR/build-id")"
ENGINE_SERIAL="$(release_field engine_serial)"
ENGINE_NAME="$(release_field engine_name)"
RELEASE_ID="$(release_field release_id)"
RELEASE_BUILD="$(release_field release_build)"
RUNTIME_SERIAL="$(release_field runtime_serial)"
RUNTIME_VERSION="$(release_field runtime_version)"
ASSET_NAME="$(release_field asset_name)"
ASSET_URL="$(release_field asset_url)"
GITHUB_TAG="$(release_field github_tag)"
GITHUB_TITLE="$(release_field github_release_name)"
NOTES_MARKDOWN="$(release_field notes_markdown)"
ASSET_RELATIVE="$(release_field asset_path_in_run)"
ASSET_PATH="$RUN_DIR/$ASSET_RELATIVE"
[ -n "$ENGINE_SERIAL" ] && [ -n "$RELEASE_ID" ] && [ -n "$ASSET_NAME" ] || fail "release.json is incomplete"
[ -f "$RUN_DIR/engine-asset.zip" ] || fail "engine-asset.zip is missing"
[ -f "$ASSET_PATH" ] || fail "named engine asset is missing at $ASSET_PATH"
ACTUAL_SHA="$(shasum -a 256 "$RUN_DIR/engine-asset.zip" | awk '{print $1}')"
[ "$ACTUAL_SHA" = "$BUILD_ID" ] || fail "engine-asset.zip sha256 does not match build-id"
NAMED_SHA="$(shasum -a 256 "$ASSET_PATH" | awk '{print $1}')"
[ "$NAMED_SHA" = "$BUILD_ID" ] || fail "named engine asset sha256 does not match build-id"

REQUIRED_FILE="$PIPELINE_ROOT/gates/REQUIRED"
[ -f "$REQUIRED_FILE" ] || refuse "gate list $REQUIRED_FILE is missing"
gate_count=0
while IFS= read -r gate_line || [ -n "$gate_line" ]; do
  gate="$(printf '%s' "$gate_line" | tr -d '[:space:]')"
  [ -n "$gate" ] || continue
  gate="$(basename "$gate")"
  gate="${gate%.sh}"
  gate="${gate%.pass}"
  gate_count=$((gate_count + 1))
  pass_file="$RUN_DIR/gates/$gate.pass"
  [ -f "$pass_file" ] || refuse "required gate $gate has no pass file"
  pass_value="$(tr -d '[:space:]' < "$pass_file")"
  case "$gate" in
    1[0-9]-*) expected="pre" ;;
    *) expected="$BUILD_ID" ;;
  esac
  [ "$pass_value" = "$expected" ] || refuse "required gate $gate passed for $pass_value, not $expected"
done < "$REQUIRED_FILE"
[ "$gate_count" -gt 0 ] || refuse "gate list $REQUIRED_FILE is empty"

log "all $gate_count required gates match the package build"

EXPECTED_PATHS=(
  "docs/update/v1/beta.json"
  "docs/update/v1/beta.payload.json"
  "docs/update/v1/stable.json"
  "docs/update/v1/stable.payload.json"
  "docs/release-notes/$RELEASE_ID.html"
)

path_allowed() {
  local path="$1" expected
  for expected in "${EXPECTED_PATHS[@]}"; do
    [ "$path" = "$expected" ] && return 0
  done
  return 1
}

dirty_paths_allowed() {
  local line path
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    path="${line:3}"
    case "$path" in
      *" -> "*) path="${path##* -> }" ;;
    esac
    path_allowed "$path" || return 1
  done < <(git -C "$ARC_DIST_REPO" status --porcelain)
}

payload_matches_release() {
  python3 - "$1" "$RELEASE_ID" "$ENGINE_SERIAL" <<'PY'
import base64, json, sys
try:
    envelope = json.load(open(sys.argv[1]))
    payload = json.loads(base64.b64decode(envelope["payload"]))
    release = payload["release"]
    ok = release["id"] == sys.argv[2] and int(release["engine"]) == int(sys.argv[3])
except Exception:
    ok = False
print("yes" if ok else "no")
PY
}

payload_summary() {
  python3 - "$1" <<'PY'
import base64, json, sys
envelope = json.load(open(sys.argv[1]))
payload = json.loads(base64.b64decode(envelope["payload"]))
delegation = json.loads(base64.b64decode(envelope["delegation"]["payload"]))
release = payload["release"]
print(json.dumps({
    "serial": int(payload["serial"]),
    "build": int(release["build"]),
    "engine": int(release["engine"]),
    "runtime": int(release["runtime"]),
    "delegation_version": int(delegation["version"]),
}, sort_keys=True))
PY
}

log "fetching $ARC_DIST_REPO"
git -C "$ARC_DIST_REPO" fetch origin >> "$LOG" 2>&1
branch="$(git -C "$ARC_DIST_REPO" symbolic-ref --short HEAD 2>/dev/null || true)"
[ "$branch" = "main" ] || fail "$ARC_DIST_REPO is on ${branch:-no branch}, not main"
HEAD_BEFORE="$(git -C "$ARC_DIST_REPO" rev-parse HEAD)"
ORIGIN_MAIN="$(git -C "$ARC_DIST_REPO" rev-parse origin/main)"
DIST_CLEAN=0
if git -C "$ARC_DIST_REPO" diff-index --quiet HEAD -- && [ -z "$(git -C "$ARC_DIST_REPO" status --porcelain)" ]; then
  DIST_CLEAN=1
fi

MODE=""
PUBLISH_COMMIT=""
if [ "$HEAD_BEFORE" = "$ORIGIN_MAIN" ]; then
  if [ "$DIST_CLEAN" -eq 1 ]; then
    stable_match="$(payload_matches_release "$ARC_DIST_REPO/docs/update/v1/stable.json")"
    beta_match="$(payload_matches_release "$ARC_DIST_REPO/docs/update/v1/beta.json")"
    if [ "$stable_match" = yes ] && [ "$beta_match" = yes ]; then
      MODE="already-published"
      PUBLISH_COMMIT="$HEAD_BEFORE"
    else
      MODE="fresh"
    fi
  elif [ -f "$RUN_DIR/publish-state" ] && grep -Eq '^(docs-writing|docs-written)$' "$RUN_DIR/publish-state" && dirty_paths_allowed; then
    MODE="fresh"
  else
    fail "$ARC_DIST_REPO main is not clean"
  fi
else
  ahead_count="$(git -C "$ARC_DIST_REPO" rev-list --count origin/main..HEAD)"
  subject="$(git -C "$ARC_DIST_REPO" log -1 --format=%s HEAD)"
  expected_subject="Publish Arc Alive $RELEASE_ID on beta and stable"
  stable_match="$(payload_matches_release "$ARC_DIST_REPO/docs/update/v1/stable.json")"
  beta_match="$(payload_matches_release "$ARC_DIST_REPO/docs/update/v1/beta.json")"
  if [ "$DIST_CLEAN" -eq 1 ] && [ "$ahead_count" = "1" ] && [ "$subject" = "$expected_subject" ] && [ "$stable_match" = yes ] && [ "$beta_match" = yes ]; then
    MODE="resume-push"
    PUBLISH_COMMIT="$HEAD_BEFORE"
  else
    fail "$ARC_DIST_REPO main does not equal origin/main and is not a resumable publish commit"
  fi
fi
log "distribution repository mode: $MODE"

create_or_verify_release() {
  [ "$DRY_RUN" -eq 0 ] || return 0
  local release_json exists asset_digest immutable upload_needed download_path download_sha
  release_json="$RUN_DIR/work/gh-release.json"
  if gh release view "$GITHUB_TAG" --repo "$ARC_GH_REPO" --json tagName,isImmutable,assets > "$release_json" 2>/dev/null; then
    exists=1
  else
    exists=0
  fi
  if [ "$exists" -eq 0 ]; then
    log "creating GitHub release $GITHUB_TAG"
    printf '%s\n' "$(release_field github_release_body)" > "$RUN_DIR/work/github-release-notes.md"
    gh release create "$GITHUB_TAG" --repo "$ARC_GH_REPO" --title "$GITHUB_TITLE" --notes-file "$RUN_DIR/work/github-release-notes.md" --latest=false >> "$LOG" 2>&1
    gh release view "$GITHUB_TAG" --repo "$ARC_GH_REPO" --json tagName,isImmutable,assets > "$release_json"
  else
    log "GitHub release $GITHUB_TAG already exists"
  fi
  immutable="$(jq -r '.isImmutable // empty' "$release_json")"
  [ "$immutable" = "true" ] || fail "GitHub release $GITHUB_TAG is not immutable"
  asset_digest="$(jq -r --arg name "$ASSET_NAME" '.assets[] | select(.name == $name) | .digest // empty' "$release_json" | head -n 1)"
  upload_needed=0
  if [ -z "$asset_digest" ]; then
    upload_needed=1
  elif [ "$asset_digest" != "sha256:$BUILD_ID" ]; then
    fail "existing asset $ASSET_NAME has digest $asset_digest, expected sha256:$BUILD_ID"
  fi
  if [ "$upload_needed" -eq 1 ]; then
    log "uploading $ASSET_NAME"
    gh release upload "$GITHUB_TAG" "$ASSET_PATH" --repo "$ARC_GH_REPO" >> "$LOG" 2>&1
  fi
  log "downloading the public asset for verification"
  download_path="$RUN_DIR/work/downloaded-$ASSET_NAME"
  curl -fL --retry 2 --connect-timeout 20 -o "$download_path" "$ASSET_URL" >> "$LOG" 2>&1
  download_sha="$(shasum -a 256 "$download_path" | awk '{print $1}')"
  rm -f "$download_path"
  [ "$download_sha" = "$BUILD_ID" ] || fail "downloaded asset sha256 $download_sha does not match $BUILD_ID"
}

WORK_DIR="$RUN_DIR/work"
mkdir -p "$WORK_DIR"
create_or_verify_release

OUTPUT_ROOT=""
if [ "$DRY_RUN" -eq 1 ]; then
  OUTPUT_ROOT="$RUN_DIR/dry-run-work"
  python3 - "$OUTPUT_ROOT" <<'PY'
import shutil, sys
shutil.rmtree(sys.argv[1], ignore_errors=True)
PY
  mkdir -p "$OUTPUT_ROOT"
  cp -R "$ARC_DIST_REPO/docs" "$OUTPUT_ROOT/docs"
else
  OUTPUT_ROOT="$ARC_DIST_REPO"
fi

BASELINE_DIR="$WORK_DIR/baseline"
mkdir -p "$BASELINE_DIR"
for channel in beta stable; do
  git -C "$ARC_DIST_REPO" show "origin/main:docs/update/v1/$channel.json" > "$BASELINE_DIR/$channel.json"
done

printf '%s\n' "$NOTES_MARKDOWN" > "$WORK_DIR/notes.md"
python3 - "$BASELINE_DIR/stable.json" "$BASELINE_DIR/beta.json" "$RUN_DIR" "$WORK_DIR" <<'PY'
import base64, json, os, sys

stable_path, beta_path, run_dir, work_dir = sys.argv[1:]
release_info = json.load(open(os.path.join(run_dir, "release.json")))

def load(path):
    envelope = json.load(open(path))
    return json.loads(base64.b64decode(envelope["payload"]))

stable = load(stable_path)
beta = load(beta_path)
runtime_serial = int(release_info["runtime_serial"])
for channel, payload in (("stable", stable), ("beta", beta)):
    if int(payload["release"]["runtime"]) != runtime_serial:
        raise SystemExit(f"{channel} runtime does not match release.json")
runtime = next((item for item in stable["runtimes"] if int(item["serial"]) == runtime_serial), None)
if runtime is None:
    raise SystemExit("stable manifest does not describe the target runtime")
runtime_path = os.path.join(work_dir, f"runtime-{runtime_serial}.json")
with open(runtime_path, "w") as handle:
    json.dump(runtime, handle, indent=2, sort_keys=True)
    handle.write("\n")
runtime_urls = runtime.get("asset", {}).get("urls", [])
if not runtime_urls:
    raise SystemExit("target runtime metadata has no asset URLs")
for channel in ("beta", "stable"):
    description = {
        "channel": channel,
        "release": {
            "id": release_info["release_id"],
            "sequence": int(release_info["release_sequence"]),
            "title": release_info["release_title"],
            "notes_html_file": os.path.join(work_dir, "notes.md"),
            "notes_url": release_info["notes_url"],
            "engine": int(release_info["engine_serial"]),
            "runtime": runtime_serial,
            "rollout_percent": int(release_info.get("rollout_percent", 100)),
            "critical": False,
        },
        "engine_assets": [{
            "metadata": os.path.join(run_dir, "engine.json"),
            "urls": [release_info["asset_url"]],
        }],
        "runtime_assets": [{
            "metadata": runtime_path,
            "urls": runtime_urls,
        }],
    }
    path = os.path.join(work_dir, f"description-{channel}.json")
    with open(path, "w") as handle:
        json.dump(description, handle, indent=2, sort_keys=True)
        handle.write("\n")
PY

sign_channel() {
  local channel="$1"
  local output="$OUTPUT_ROOT/docs/update/v1/$channel.json"
  local sign_json="$WORK_DIR/sign-$channel.json"
  mkdir -p "$(dirname "$output")"
  log "dry-running $channel manifest signature"
  "$ARC_DIST_REPO/scripts/manifest.sh" update \
    --description "$WORK_DIR/description-$channel.json" \
    --existing "$BASELINE_DIR/$channel.json" \
    --delegation "$ARC_RELEASE_KEY_DIR/delegation.json" \
    --release-key "$ARC_RELEASE_KEY_DIR/release.ed25519.json" \
    --output "$output" \
    --dry-run > "$WORK_DIR/sign-$channel-dry.json" 2>> "$LOG"
  log "signing $channel manifest"
  if [ "$DRY_RUN" -eq 0 ]; then
    printf 'docs-writing\n' >> "$RUN_DIR/publish-state"
  fi
  "$ARC_DIST_REPO/scripts/manifest.sh" update \
    --description "$WORK_DIR/description-$channel.json" \
    --existing "$BASELINE_DIR/$channel.json" \
    --delegation "$ARC_RELEASE_KEY_DIR/delegation.json" \
    --release-key "$ARC_RELEASE_KEY_DIR/release.ed25519.json" \
    --output "$output" > "$sign_json" 2>> "$LOG"
}

plan_channel() {
  local channel="$1"
  log "checking publish plan for $channel"
  "$ARC_DIST_REPO/scripts/publish-plan.sh" \
    --envelope "$OUTPUT_ROOT/docs/update/v1/$channel.json" \
    --payload "$OUTPUT_ROOT/docs/update/v1/$channel.payload.json" \
    --notes-html "$WORK_DIR/notes.md" \
    --asset "$ASSET_PATH" \
    --dry-run > "$WORK_DIR/plan-$channel-dry.json" 2>> "$LOG"
  "$ARC_DIST_REPO/scripts/publish-plan.sh" \
    --envelope "$OUTPUT_ROOT/docs/update/v1/$channel.json" \
    --payload "$OUTPUT_ROOT/docs/update/v1/$channel.payload.json" \
    --notes-html "$WORK_DIR/notes.md" \
    --asset "$ASSET_PATH" \
    --output-dir "$OUTPUT_ROOT" > "$WORK_DIR/plan-$channel.json" 2>> "$LOG"
}

if [ "$MODE" = "fresh" ]; then
  sign_channel beta
  sign_channel stable
  plan_channel beta
  plan_channel stable
  printf 'docs-written\n' >> "$RUN_DIR/publish-state"
fi

wait_for_workflow() {
  local commit="$1"
  local deadline=$(( $(date +%s) + ${ARC_WORKFLOW_TIMEOUT:-2700} ))
  local runs run_id status conclusion
  while [ "$(date +%s)" -lt "$deadline" ]; do
    runs="$(gh run list --repo "$ARC_GH_REPO" --workflow publish-pages.yml --commit "$commit" --limit 5 --json databaseId,status,conclusion 2>/dev/null || true)"
    run_id="$(jq -r '.[0].databaseId // empty' <<<"$runs" 2>/dev/null || true)"
    if [ -n "$run_id" ]; then
      status="$(jq -r '.[0].status // empty' <<<"$runs")"
      conclusion="$(jq -r '.[0].conclusion // empty' <<<"$runs")"
      if [ "$status" = "completed" ]; then
        [ "$conclusion" = "success" ] && return 0
        fail "publish-pages workflow failed for $commit with conclusion $conclusion"
      fi
    fi
    sleep 10
  done
  fail "timed out waiting for publish-pages workflow for $commit"
}

finish_result() {
  local status="$1" commit="${2:-}"
  python3 - "$RUN_DIR/publish-result.json" "$status" "$commit" "$DRY_RUN" <<'PY'
import json, sys
path, status, commit, dry_run = sys.argv[1:]
data = {"ok": status == "ok", "status": status, "commit": commit or None, "dry_run": dry_run == "1"}
with open(path, "w") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

if [ "$DRY_RUN" -eq 1 ]; then
  for channel in beta stable; do
    "$ARC_DIST_REPO/scripts/release-tool.sh" publish verify-envelope \
      --envelope "$OUTPUT_ROOT/docs/update/v1/$channel.json" \
      --channel "$channel" > "$WORK_DIR/verified-$channel.json" 2>> "$LOG"
  done
  finish_result ok ""
  log "dry run complete; signed output is under $OUTPUT_ROOT"
  exit 0
fi

if [ "$MODE" = "fresh" ]; then
  if ! dirty_paths_allowed; then
    fail "$ARC_DIST_REPO contains changes outside the expected docs publication files"
  fi
  STABLE_SUMMARY="$(payload_summary "$ARC_DIST_REPO/docs/update/v1/stable.json")"
  BETA_SUMMARY="$(payload_summary "$ARC_DIST_REPO/docs/update/v1/beta.json")"
  STABLE_MANIFEST_SERIAL="$(jq -r '.serial' <<<"$STABLE_SUMMARY")"
  BETA_MANIFEST_SERIAL="$(jq -r '.serial' <<<"$BETA_SUMMARY")"
  DELEGATION_VERSION="$(jq -r '.delegation_version' <<<"$STABLE_SUMMARY")"
  if [ "$STABLE_MANIFEST_SERIAL" = "$BETA_MANIFEST_SERIAL" ]; then
    serial_text="manifest serial $STABLE_MANIFEST_SERIAL"
  else
    serial_text="manifest serials beta $BETA_MANIFEST_SERIAL and stable $STABLE_MANIFEST_SERIAL"
  fi
  cat > "$WORK_DIR/commit-message.txt" <<EOF
Publish Arc Alive $RELEASE_ID on beta and stable

Engine $ENGINE_SERIAL (Chromium $ENGINE_NAME) with runtime $RUNTIME_SERIAL ($RUNTIME_VERSION) unchanged. Rollout 100 percent on both channels, $serial_text, build $RELEASE_BUILD, delegation version $DELEGATION_VERSION.
EOF
  log "committing signed docs"
  git -C "$ARC_DIST_REPO" add "${EXPECTED_PATHS[@]}"
  git -C "$ARC_DIST_REPO" commit -F "$WORK_DIR/commit-message.txt" >> "$LOG" 2>&1
  PUBLISH_COMMIT="$(git -C "$ARC_DIST_REPO" rev-parse HEAD)"
  printf 'committed %s\n' "$PUBLISH_COMMIT" >> "$RUN_DIR/publish-state"
fi

if [ "$MODE" = "fresh" ] || [ "$MODE" = "resume-push" ]; then
  log "pushing main"
  git -C "$ARC_DIST_REPO" push origin main >> "$LOG" 2>&1
  printf 'pushed %s\n' "$PUBLISH_COMMIT" >> "$RUN_DIR/publish-state"
fi

[ -n "$PUBLISH_COMMIT" ] || PUBLISH_COMMIT="$(git -C "$ARC_DIST_REPO" rev-parse HEAD)"
log "waiting for publish-pages at $PUBLISH_COMMIT"
wait_for_workflow "$PUBLISH_COMMIT"
printf 'workflow-success %s\n' "$PUBLISH_COMMIT" >> "$RUN_DIR/publish-state"

log "verifying live manifests"
if "$PIPELINE_ROOT/verify-live.sh" "$RUN_DIR" >> "$LOG" 2>&1; then
  printf 'verified\n' >> "$RUN_DIR/publish-state"
  finish_result ok "$PUBLISH_COMMIT"
  log "publication complete at commit $PUBLISH_COMMIT"
else
  log "live verification failed; starting rollback"
  if "$PIPELINE_ROOT/rollback.sh" "$RUN_DIR" >> "$LOG" 2>&1; then
    fail "live verification failed; automatic rollback was published"
  else
    fail "live verification failed and automatic rollback also failed"
  fi
fi
