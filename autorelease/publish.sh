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
export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1 GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60

fail() {
  echo "error: $*" >&2
  exit 1
}

refuse() {
  echo "error: $*" >&2
  exit 2
}

burned() {
  echo "error: $*" >&2
  exit 5
}

paused() {
  echo "error: $*" >&2
  exit 6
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

with_timeout() {
  local seconds="$1"
  shift
  python3 -c '
import subprocess, sys
try:
    raise SystemExit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired:
    print(f"timed out after {sys.argv[1]} seconds: {sys.argv[2]}", file=sys.stderr)
    raise SystemExit(124)
' "$seconds" "$@"
}

RELEASE_JSON="$RUN_DIR/release.json"
release_field() {
  jq -r --arg key "$1" '.[$key] // empty' "$RELEASE_JSON"
}

load_release_fields() {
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
}

[ -f "$RELEASE_JSON" ] || fail "release.json is missing; run package-engine.sh first"
[ -f "$RUN_DIR/build-id" ] || fail "build-id is missing; run package-engine.sh first"
[ -f "$RUN_DIR/engine.json" ] || fail "engine.json is missing; run package-engine.sh first"
BUILD_ID="$(tr -d '[:space:]' < "$RUN_DIR/build-id")"
printf '%s' "$BUILD_ID" | grep -Eq '^[0-9a-f]{64}$' || fail "build-id is not a SHA-256"
load_release_fields
[ -n "$ENGINE_SERIAL" ] && [ -n "$RELEASE_ID" ] && [ -n "$ASSET_NAME" ] && [ -n "$GITHUB_TAG" ] || fail "release.json is incomplete"
[ "$GITHUB_TAG" = "engine-$ENGINE_SERIAL" ] || fail "release.json tag $GITHUB_TAG does not name engine $ENGINE_SERIAL"
[ "${ASSET_URL##*/}" = "$ASSET_NAME" ] || fail "release.json asset URL does not end in $ASSET_NAME"
[ "$ASSET_URL" = "https://github.com/$ARC_GH_REPO/releases/download/$GITHUB_TAG/$ASSET_NAME" ] || fail "release.json asset URL is not the $GITHUB_TAG download URL"
[ -f "$RUN_DIR/engine-asset.zip" ] || fail "engine-asset.zip is missing"
[ -f "$ASSET_PATH" ] || fail "named engine asset is missing at $ASSET_PATH"
ACTUAL_SHA="$(shasum -a 256 "$RUN_DIR/engine-asset.zip" | awk '{print $1}')"
[ "$ACTUAL_SHA" = "$BUILD_ID" ] || fail "engine-asset.zip sha256 does not match build-id"
NAMED_SHA="$(shasum -a 256 "$ASSET_PATH" | awk '{print $1}')"
[ "$NAMED_SHA" = "$BUILD_ID" ] || fail "named engine asset sha256 does not match build-id"
[ "$(jq -r '.asset.sha256 // empty' "$RUN_DIR/engine.json")" = "$BUILD_ID" ] || fail "engine.json does not describe the gated asset"
[ "$(jq -r '.serial // empty' "$RUN_DIR/engine.json")" = "$ENGINE_SERIAL" ] || fail "engine.json serial does not match release.json"
ASSET_SIZE="$(wc -c < "$ASSET_PATH" | tr -d ' ')"
[ "$(jq -r '.asset.size // empty' "$RUN_DIR/engine.json")" = "$ASSET_SIZE" ] || fail "engine.json size does not match the gated asset"

REQUIRED_FILE="$PIPELINE_ROOT/gates/REQUIRED"
check_gates() {
  local gate_line gate pass_file pass_value expected gate_count=0
  [ -f "$REQUIRED_FILE" ] || refuse "gate list $REQUIRED_FILE is missing"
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
}
check_gates

generated_path() {
  case "$1" in
    docs/update/v1/beta.json|docs/update/v1/beta.payload.json|docs/update/v1/stable.json|docs/update/v1/stable.payload.json) return 0 ;;
  esac
  printf '%s' "$1" | grep -Eq '^docs/release-notes/[0-9]{4}\.[0-9]{2}\.[0-9]+\.html$'
}

porcelain_entries() {
  git -C "$ARC_DIST_REPO" status --porcelain --untracked-files=all | while IFS= read -r line; do
    [ -n "$line" ] || continue
    path="${line:3}"
    case "$path" in
      *" -> "*) path="${path##* -> }" ;;
    esac
    printf '%s\t%s\n' "${line:0:2}" "$path"
  done
}

only_generated_changes() {
  local code path
  while IFS=$'\t' read -r code path; do
    generated_path "$path" || return 1
  done < <(porcelain_entries)
}

discard_generated_changes() {
  local code path
  while IFS=$'\t' read -r code path; do
    if [ "$code" = "??" ]; then
      rm -f "${ARC_DIST_REPO:?}/$path"
    else
      git -C "$ARC_DIST_REPO" checkout HEAD -- "$path"
    fi
  done < <(porcelain_entries)
}

manifest_info() {
  python3 - "$1" "$ENGINE_SERIAL" <<'PY'
import base64, json, sys
envelope = json.load(open(sys.argv[1]))
payload = json.loads(base64.b64decode(envelope["payload"]))
release = payload["release"]
ours = int(sys.argv[2])
entry = next((item for item in payload["engines"] if int(item["serial"]) == ours), None)
delegation = json.loads(base64.b64decode(envelope["delegation"]["payload"]))
print(json.dumps({
    "delegation_version": int(delegation["version"]),
    "serial": int(payload["serial"]),
    "id": release["id"],
    "build": int(release["build"]),
    "engine": int(release["engine"]),
    "runtime": int(release["runtime"]),
    "our_engine_sha256": entry["asset"]["sha256"] if entry else "",
    "rollback_from": int((payload.get("rollback") or {}).get("from", 0)),
}, sort_keys=True))
PY
}

publishes_this_build() {
  local info
  info="$(manifest_info "$1")" || return 1
  [ "$(jq -r '.engine' <<<"$info")" = "$ENGINE_SERIAL" ] && [ "$(jq -r '.our_engine_sha256' <<<"$info")" = "$BUILD_ID" ]
}

commit_is_our_publication() {
  local commit="$1" path tmp channels
  case "$(git -C "$ARC_DIST_REPO" log -1 --format=%s "$commit")" in
    "Publish Arc Alive "*" on beta and stable") channels="beta stable" ;;
    "Publish Arc Alive "*" on stable") channels="stable" ;;
    *) return 1 ;;
  esac
  while IFS= read -r path; do
    generated_path "$path" || return 1
  done < <(git -C "$ARC_DIST_REPO" diff --name-only "$commit^" "$commit")
  tmp="$WORK_DIR/commit-check.json"
  for channel in $channels; do
    git -C "$ARC_DIST_REPO" show "$commit:docs/update/v1/$channel.json" > "$tmp" || return 1
    publishes_this_build "$tmp" || return 1
  done
}

WORK_DIR="$RUN_DIR/work"
mkdir -p "$WORK_DIR"
BASELINE_DIR="$WORK_DIR/baseline"
mkdir -p "$BASELINE_DIR"

log "fetching $ARC_DIST_REPO"
with_timeout 300 git -C "$ARC_DIST_REPO" fetch origin >> "$LOG" 2>&1 || fail "git fetch of $ARC_DIST_REPO failed"
ORIGIN_MAIN="$(git -C "$ARC_DIST_REPO" rev-parse origin/main)"

MODE=""
PUBLISH_COMMIT=""
if [ "$DRY_RUN" -eq 1 ]; then
  MODE="fresh"
else
  branch="$(git -C "$ARC_DIST_REPO" symbolic-ref --short HEAD 2>/dev/null || true)"
  [ "$branch" = "main" ] || fail "$ARC_DIST_REPO is on ${branch:-no branch}, not main"
  if [ -n "$(git -C "$ARC_DIST_REPO" status --porcelain --untracked-files=all)" ]; then
    if [ -f "$RUN_DIR/publish-state" ] && grep -Eq '^(docs-writing|docs-written)$' "$RUN_DIR/publish-state" && only_generated_changes; then
      log "discarding partially written docs from an interrupted publish"
      discard_generated_changes
    fi
    [ -z "$(git -C "$ARC_DIST_REPO" status --porcelain --untracked-files=all)" ] || fail "$ARC_DIST_REPO has uncommitted changes outside an interrupted publish"
  fi
  HEAD_BEFORE="$(git -C "$ARC_DIST_REPO" rev-parse HEAD)"
  if [ "$HEAD_BEFORE" != "$ORIGIN_MAIN" ]; then
    if git -C "$ARC_DIST_REPO" merge-base --is-ancestor HEAD origin/main; then
      log "fast-forwarding $ARC_DIST_REPO to origin/main"
      git -C "$ARC_DIST_REPO" merge --ff-only origin/main >> "$LOG" 2>&1
    elif [ "$(git -C "$ARC_DIST_REPO" rev-list --count origin/main..HEAD)" = "1" ] && commit_is_our_publication HEAD; then
      if [ "$(git -C "$ARC_DIST_REPO" rev-parse HEAD^)" = "$ORIGIN_MAIN" ]; then
        MODE="resume-push"
        PUBLISH_COMMIT="$HEAD_BEFORE"
      elif git -C "$ARC_DIST_REPO" merge-base --is-ancestor HEAD^ origin/main; then
        log "origin/main moved past the base of unpushed publish commit $HEAD_BEFORE; discarding it to re-sign"
        printf 'discarded %s\n' "$HEAD_BEFORE" >> "$RUN_DIR/publish-state"
        git -C "$ARC_DIST_REPO" reset --hard origin/main >> "$LOG" 2>&1
      else
        fail "$ARC_DIST_REPO has an unpushed publish commit that does not sit on origin/main history"
      fi
    else
      fail "$ARC_DIST_REPO main has commits that are not on origin/main and are not a resumable publish commit"
    fi
  fi
fi

check_gates
for channel in beta stable; do
  git -C "$ARC_DIST_REPO" show "origin/main:docs/update/v1/$channel.json" > "$BASELINE_DIR/$channel.json"
done

STABLE_BASE_RUNTIME="$(jq -r '.runtime' <<<"$(manifest_info "$BASELINE_DIR/stable.json")")"
BETA_BASE_INFO="$(manifest_info "$BASELINE_DIR/beta.json")"
BETA_BASE_RUNTIME="$(jq -r '.runtime' <<<"$BETA_BASE_INFO")"
CHANNELS="beta stable"
SKIP_NOTE=""
if [ "$BETA_BASE_RUNTIME" != "$STABLE_BASE_RUNTIME" ]; then
  CHANNELS="stable"
  SKIP_NOTE="Beta stays on release $(jq -r '.id' <<<"$BETA_BASE_INFO") because its runtime $BETA_BASE_RUNTIME differs from the stable runtime $STABLE_BASE_RUNTIME; the autonomous pipeline only ships engine updates on the stable runtime."
  log "beta runtime $BETA_BASE_RUNTIME differs from stable runtime $STABLE_BASE_RUNTIME; publishing to stable only and leaving beta unchanged"
fi
CHANNEL_MANIFEST_PATHS=()
for channel in $CHANNELS; do
  CHANNEL_MANIFEST_PATHS+=("docs/update/v1/$channel.json" "docs/update/v1/$channel.payload.json")
done
printf '%s\n' "$CHANNELS" > "$RUN_DIR/publish-channels"
if [ -n "$SKIP_NOTE" ]; then
  printf '%s\n' "$SKIP_NOTE" > "$RUN_DIR/publish-skipped"
else
  rm -f "$RUN_DIR/publish-skipped"
fi

all_channels_publish_this_build() {
  local channel
  for channel in $CHANNELS; do
    publishes_this_build "$BASELINE_DIR/$channel.json" || return 1
  done
}

if [ -z "$MODE" ]; then
  if all_channels_publish_this_build; then
    MODE="already-published"
    PUBLISH_COMMIT="$(git -C "$ARC_DIST_REPO" log -1 --format=%H origin/main -- "${CHANNEL_MANIFEST_PATHS[@]}")"
  else
    MODE="fresh"
  fi
fi
log "distribution repository mode: $MODE"

if [ "$MODE" = "fresh" ]; then
  for channel in beta stable; do
    info="$(manifest_info "$BASELINE_DIR/$channel.json")"
    rollback_from="$(jq -r '.rollback_from' <<<"$info")"
    [ "$rollback_from" = 0 ] || paused "$channel carries a rollback directive from engine $rollback_from; autonomous publishing stays paused until the owner clears it with \"rollback\": null"
  done
  for channel in $CHANNELS; do
    info="$(manifest_info "$BASELINE_DIR/$channel.json")"
    published_engine="$(jq -r '.engine' <<<"$info")"
    published_sha="$(jq -r '.our_engine_sha256' <<<"$info")"
    [ "$published_engine" -le "$ENGINE_SERIAL" ] || fail "$channel already targets newer engine $published_engine than this run's $ENGINE_SERIAL"
    if [ -n "$published_sha" ] && [ "$published_sha" != "$BUILD_ID" ]; then
      burned "$channel already describes engine $ENGINE_SERIAL with a different asset; the serial is immutable and the run must be repackaged"
    fi
  done

  RELEASE_IDS=()
  while IFS= read -r notes_path; do
    case "$notes_path" in
      *.html) RELEASE_IDS+=("$(basename "$notes_path" .html)") ;;
    esac
  done < <(git -C "$ARC_DIST_REPO" ls-tree --name-only origin/main docs/release-notes/)
  RELEASE_IDS+=("$(jq -r '.id' <<<"$(manifest_info "$BASELINE_DIR/stable.json")")" "$(jq -r '.id' <<<"$(manifest_info "$BASELINE_DIR/beta.json")")")
  NEW_RELEASE_ID="$(release_meta_next_release_id "$(date +%s)" "${RELEASE_IDS[@]}")"
  NEW_SEQUENCE="$(release_meta_next_release_sequence "$(jq -r '.build' <<<"$(manifest_info "$BASELINE_DIR/stable.json")")" "$(jq -r '.build' <<<"$(manifest_info "$BASELINE_DIR/beta.json")")")"
  NEW_BUILD="$(release_meta_build_for_sequence "$NEW_SEQUENCE")"
  EFFECTIVE_JSON="$RELEASE_JSON"
  if [ "$DRY_RUN" -eq 1 ]; then
    EFFECTIVE_JSON="$WORK_DIR/release.dry-run.json"
  fi
  python3 - "$RELEASE_JSON" "$EFFECTIVE_JSON" "$NEW_RELEASE_ID" "$NEW_SEQUENCE" "$NEW_BUILD" <<'PY'
import json, os, sys
source, target, release_id, sequence, build = sys.argv[1:]
data = json.load(open(source))
data["release_id"] = release_id
data["release_sequence"] = int(sequence)
data["release_build"] = int(build)
data["release_title"] = f"Arc Alive {release_id}"
data["notes_url"] = f"https://arc.axu.dev/release-notes/{release_id}.html"
temporary = target + ".tmp"
with open(temporary, "w") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
os.replace(temporary, target)
PY
  if [ "$NEW_RELEASE_ID" != "$RELEASE_ID" ] || [ "$NEW_BUILD" != "$RELEASE_BUILD" ]; then
    log "release id $NEW_RELEASE_ID build $NEW_BUILD replaces packaged $RELEASE_ID build $RELEASE_BUILD"
  fi
  RELEASE_JSON="$EFFECTIVE_JSON"
  load_release_fields
fi

release_records() {
  with_timeout 120 gh api --paginate "repos/$ARC_GH_REPO/releases?per_page=100" \
    --jq ".[] | select(.tag_name == \"$GITHUB_TAG\") | {id, draft, immutable, assets: [.assets[] | {id, name, size, digest, state}]}" \
    > "$1.lines" 2>> "$LOG" || fail "could not list GitHub releases"
  jq -s '.' "$1.lines" > "$1"
}

asset_value() {
  jq -r --arg name "$ASSET_NAME" --arg key "$2" '[.[0].assets[] | select(.name == $name)][0][$key] // empty' "$1"
}

ensure_engine_release() {
  local records="$WORK_DIR/gh-releases.json" count release_id draft digest size asset_id
  release_records "$records"
  count="$(jq 'length' "$records")"
  if [ "$count" -eq 0 ]; then
    log "creating draft GitHub release $GITHUB_TAG"
    printf '%s\n' "$(release_field github_release_body)" > "$WORK_DIR/github-release-notes.md"
    with_timeout 120 gh release create "$GITHUB_TAG" --repo "$ARC_GH_REPO" --draft --title "$GITHUB_TITLE" \
      --notes-file "$WORK_DIR/github-release-notes.md" --latest=false >> "$LOG" 2>&1 || fail "could not create draft release $GITHUB_TAG"
    release_records "$records"
    count="$(jq 'length' "$records")"
  fi
  [ "$count" -eq 1 ] || fail "expected one GitHub release for $GITHUB_TAG, found $count"
  release_id="$(jq -r '.[0].id' "$records")"
  draft="$(jq -r '.[0].draft' "$records")"

  if [ "$draft" = "true" ]; then
    digest="$(asset_value "$records" digest)"
    size="$(asset_value "$records" size)"
    asset_id="$(asset_value "$records" id)"
    if [ -n "$asset_id" ] && { [ "$size" != "$ASSET_SIZE" ] || { [ -n "$digest" ] && [ "$digest" != "sha256:$BUILD_ID" ]; } || [ "$(asset_value "$records" state)" != "uploaded" ]; }; then
      log "removing mismatched draft asset $ASSET_NAME"
      with_timeout 120 gh api -X DELETE "repos/$ARC_GH_REPO/releases/assets/$asset_id" >> "$LOG" 2>&1 || fail "could not delete draft asset"
      asset_id=""
    fi
    if [ -z "$asset_id" ]; then
      log "uploading $ASSET_NAME to draft $GITHUB_TAG"
      with_timeout 3600 gh release upload "$GITHUB_TAG" "$ASSET_PATH" --repo "$ARC_GH_REPO" >> "$LOG" 2>&1 || fail "upload of $ASSET_NAME failed"
      release_records "$records"
    fi
    [ "$(asset_value "$records" size)" = "$ASSET_SIZE" ] || fail "draft asset size does not match the gated asset"
    digest="$(asset_value "$records" digest)"
    if [ -n "$digest" ] && [ "$digest" != "sha256:$BUILD_ID" ]; then
      fail "draft asset digest $digest does not match sha256:$BUILD_ID"
    fi
    log "publishing GitHub release $GITHUB_TAG"
    with_timeout 120 gh api -X PATCH "repos/$ARC_GH_REPO/releases/$release_id" -F draft=false -f make_latest=false >> "$LOG" 2>&1 || fail "could not publish release $GITHUB_TAG"
    release_records "$records"
  else
    log "GitHub release $GITHUB_TAG is already published"
  fi

  [ "$(jq -r '.[0].draft' "$records")" = "false" ] || fail "GitHub release $GITHUB_TAG is still a draft"
  [ "$(jq -r '.[0].immutable' "$records")" = "true" ] || fail "GitHub release $GITHUB_TAG is not immutable"
  digest="$(asset_value "$records" digest)"
  if [ -z "$digest" ]; then
    burned "published release $GITHUB_TAG has no $ASSET_NAME asset; it is immutable, so engine serial $ENGINE_SERIAL cannot be used and the run must be repackaged"
  fi
  [ "$digest" = "sha256:$BUILD_ID" ] || burned "published asset $ASSET_NAME has digest $digest, expected sha256:$BUILD_ID; the immutable asset cannot be replaced and the run must be repackaged"
}

verify_public_asset() {
  local download_path download_sha attempt
  download_path="$WORK_DIR/downloaded-$ASSET_NAME"
  for attempt in 1 2 3 4 5 6; do
    rm -f "$download_path"
    if curl -fsSL --connect-timeout 20 --max-time 1800 -o "$download_path" "$ASSET_URL" 2>> "$LOG"; then
      download_sha="$(shasum -a 256 "$download_path" | awk '{print $1}')"
      rm -f "$download_path"
      [ "$download_sha" = "$BUILD_ID" ] || fail "downloaded asset sha256 $download_sha does not match $BUILD_ID"
      return 0
    fi
    log "public asset download attempt $attempt failed"
    sleep 20
  done
  fail "could not download $ASSET_URL"
}

OUTPUT_ROOT=""
if [ "$DRY_RUN" -eq 1 ]; then
  OUTPUT_ROOT="$RUN_DIR/dry-run-work"
  python3 - "$OUTPUT_ROOT" <<'PY'
import shutil, sys
shutil.rmtree(sys.argv[1], ignore_errors=True)
PY
  mkdir -p "$OUTPUT_ROOT"
  git -C "$ARC_DIST_REPO" archive --format=tar origin/main docs | tar -x -C "$OUTPUT_ROOT"
else
  OUTPUT_ROOT="$ARC_DIST_REPO"
fi

printf '%s\n' "$NOTES_MARKDOWN" > "$WORK_DIR/notes.md"
python3 - "$BASELINE_DIR/stable.json" "$BASELINE_DIR/beta.json" "$RELEASE_JSON" "$RUN_DIR" "$WORK_DIR" "$CHANNELS" <<'PY'
import base64, json, os, sys

stable_path, beta_path, release_path, run_dir, work_dir, channels = sys.argv[1:]
channels = channels.split()
release_info = json.load(open(release_path))

def load(path):
    envelope = json.load(open(path))
    return json.loads(base64.b64decode(envelope["payload"]))

stable = load(stable_path)
beta = load(beta_path)
runtime_serial = int(release_info["runtime_serial"])
for channel, payload in (("stable", stable), ("beta", beta)):
    if channel in channels and int(payload["release"]["runtime"]) != runtime_serial:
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
for channel in channels:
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
  local channel="$1" dry_flag="${2:-}"
  local output="$OUTPUT_ROOT/docs/update/v1/$channel.json"
  local args=(
    --description "$WORK_DIR/description-$channel.json"
    --existing "$BASELINE_DIR/$channel.json"
    --delegation "$ARC_RELEASE_KEY_DIR/delegation.json"
    --release-key "$ARC_RELEASE_KEY_DIR/release.ed25519.json"
    --output "$output"
  )
  if [ -n "$dry_flag" ]; then
    log "dry-running $channel manifest signature"
    with_timeout 900 "$ARC_DIST_REPO/scripts/manifest.sh" update "${args[@]}" --dry-run > "$WORK_DIR/sign-$channel-dry.json" 2>> "$LOG" || fail "$channel manifest dry run failed"
  else
    log "signing $channel manifest"
    with_timeout 900 "$ARC_DIST_REPO/scripts/manifest.sh" update "${args[@]}" > "$WORK_DIR/sign-$channel.json" 2>> "$LOG" || fail "$channel manifest signing failed"
  fi
}

plan_channel() {
  local channel="$1"
  local args=(
    --envelope "$OUTPUT_ROOT/docs/update/v1/$channel.json"
    --payload "$OUTPUT_ROOT/docs/update/v1/$channel.payload.json"
    --notes-html "$WORK_DIR/notes.md"
    --asset "$ASSET_PATH"
  )
  log "checking publish plan for $channel"
  with_timeout 900 "$ARC_DIST_REPO/scripts/publish-plan.sh" "${args[@]}" --dry-run > "$WORK_DIR/plan-$channel-dry.json" 2>> "$LOG" || fail "$channel publish plan dry run failed"
  with_timeout 900 "$ARC_DIST_REPO/scripts/publish-plan.sh" "${args[@]}" --output-dir "$OUTPUT_ROOT" > "$WORK_DIR/plan-$channel.json" 2>> "$LOG" || fail "$channel publish plan failed"
}

wait_for_workflow() {
  local commit="$1"
  local deadline=$(( $(date +%s) + ${ARC_WORKFLOW_TIMEOUT:-2700} ))
  local runs run_id status conclusion
  while [ "$(date +%s)" -lt "$deadline" ]; do
    runs="$(with_timeout 60 gh run list --repo "$ARC_GH_REPO" --workflow publish-pages.yml --commit "$commit" --limit 5 --json databaseId,status,conclusion 2>/dev/null || true)"
    run_id="$(jq -r '.[0].databaseId // empty' <<<"$runs" 2>/dev/null || true)"
    if [ -n "$run_id" ]; then
      status="$(jq -r '.[0].status // empty' <<<"$runs")"
      conclusion="$(jq -r '.[0].conclusion // empty' <<<"$runs")"
      if [ "$status" = "completed" ]; then
        [ "$conclusion" = "success" ] && return 0
        fail "publish-pages workflow run $run_id failed for $commit with conclusion $conclusion"
      fi
    fi
    sleep 10
  done
  fail "timed out waiting for publish-pages workflow for $commit"
}

finish_result() {
  local status="$1" commit="${2:-}"
  python3 - "$RUN_DIR/publish-result.json" "$status" "$commit" "$DRY_RUN" "$RELEASE_ID" <<'PY'
import json, sys
path, status, commit, dry_run, release_id = sys.argv[1:]
data = {"ok": status in ("ok", "superseded"), "status": status, "commit": commit or None, "dry_run": dry_run == "1", "release_id": release_id}
with open(path, "w") as handle:
    json.dump(data, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

if [ "$MODE" = "fresh" ]; then
  for channel in $CHANNELS; do
    sign_channel "$channel" dry
  done
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$MODE" = "fresh" ]; then
  ensure_engine_release
  log "downloading the public asset for verification"
  verify_public_asset
fi

if [ "$MODE" = "fresh" ]; then
  if [ "$DRY_RUN" -eq 0 ]; then
    printf 'docs-writing\n' >> "$RUN_DIR/publish-state"
  fi
  for channel in $CHANNELS; do
    sign_channel "$channel"
  done
  for channel in $CHANNELS; do
    plan_channel "$channel"
  done
  if [ "$DRY_RUN" -eq 0 ]; then
    printf 'docs-written\n' >> "$RUN_DIR/publish-state"
  fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
  for channel in $CHANNELS; do
    "$ARC_DIST_REPO/scripts/release-tool.sh" publish verify-envelope \
      --envelope "$OUTPUT_ROOT/docs/update/v1/$channel.json" \
      --channel "$channel" > "$WORK_DIR/verified-$channel.json" 2>> "$LOG"
  done
  finish_result ok ""
  log "dry run complete for $RELEASE_ID; signed output is under $OUTPUT_ROOT"
  exit 0
fi

if [ "$MODE" = "fresh" ]; then
  NOTES_PATH="docs/release-notes/$RELEASE_ID.html"
  while IFS=$'\t' read -r _code path; do
    [ "$path" = "$NOTES_PATH" ] && continue
    for expected in "${CHANNEL_MANIFEST_PATHS[@]}"; do
      [ "$path" = "$expected" ] && continue 2
    done
    fail "$ARC_DIST_REPO contains changes outside the expected docs publication files: $path"
  done < <(porcelain_entries)
  STABLE_SUMMARY="$(manifest_info "$ARC_DIST_REPO/docs/update/v1/stable.json")"
  BETA_SUMMARY="$(manifest_info "$ARC_DIST_REPO/docs/update/v1/beta.json")"
  STABLE_MANIFEST_SERIAL="$(jq -r '.serial' <<<"$STABLE_SUMMARY")"
  BETA_MANIFEST_SERIAL="$(jq -r '.serial' <<<"$BETA_SUMMARY")"
  DELEGATION_VERSION="$(jq -r '.delegation_version' <<<"$STABLE_SUMMARY")"
  if [ "$CHANNELS" = "stable" ]; then
    cat > "$WORK_DIR/commit-message.txt" <<EOF
Publish Arc Alive $RELEASE_ID on stable

Engine $ENGINE_SERIAL (Chromium $ENGINE_NAME) with runtime $RUNTIME_SERIAL ($RUNTIME_VERSION) unchanged. Rollout 100 percent on stable, manifest serial $STABLE_MANIFEST_SERIAL, build $RELEASE_BUILD, delegation version $DELEGATION_VERSION. $SKIP_NOTE
EOF
  else
    if [ "$STABLE_MANIFEST_SERIAL" = "$BETA_MANIFEST_SERIAL" ]; then
      serial_text="manifest serial $STABLE_MANIFEST_SERIAL"
    else
      serial_text="manifest serials beta $BETA_MANIFEST_SERIAL and stable $STABLE_MANIFEST_SERIAL"
    fi
    cat > "$WORK_DIR/commit-message.txt" <<EOF
Publish Arc Alive $RELEASE_ID on beta and stable

Engine $ENGINE_SERIAL (Chromium $ENGINE_NAME) with runtime $RUNTIME_SERIAL ($RUNTIME_VERSION) unchanged. Rollout 100 percent on both channels, $serial_text, build $RELEASE_BUILD, delegation version $DELEGATION_VERSION.
EOF
  fi
  log "committing signed docs"
  git -C "$ARC_DIST_REPO" add -- "${CHANNEL_MANIFEST_PATHS[@]}" "$NOTES_PATH"
  git -C "$ARC_DIST_REPO" commit -F "$WORK_DIR/commit-message.txt" >> "$LOG" 2>&1
  PUBLISH_COMMIT="$(git -C "$ARC_DIST_REPO" rev-parse HEAD)"
  printf 'committed %s\n' "$PUBLISH_COMMIT" >> "$RUN_DIR/publish-state"
fi

if [ "$MODE" = "fresh" ] || [ "$MODE" = "resume-push" ]; then
  log "pushing main"
  if ! with_timeout 300 git -C "$ARC_DIST_REPO" push origin "$PUBLISH_COMMIT:refs/heads/main" >> "$LOG" 2>&1; then
    fail "push of $PUBLISH_COMMIT failed; if origin/main moved, the next run discards the commit and re-signs"
  fi
  printf 'pushed %s\n' "$PUBLISH_COMMIT" >> "$RUN_DIR/publish-state"
fi

[ -n "$PUBLISH_COMMIT" ] || fail "could not determine the publish commit"
log "waiting for publish-pages at $PUBLISH_COMMIT"
wait_for_workflow "$PUBLISH_COMMIT"
printf 'workflow-success %s\n' "$PUBLISH_COMMIT" >> "$RUN_DIR/publish-state"

log "verifying live manifests"
verify_status=0
"$PIPELINE_ROOT/verify-live.sh" "$RUN_DIR" "$PUBLISH_COMMIT" >> "$LOG" 2>&1 || verify_status=$?
case "$verify_status" in
  0)
    printf 'verified\n' >> "$RUN_DIR/publish-state"
    printf '%s\n' "$RELEASE_ID" > "$RUN_DIR/publish-release-id"
    finish_result ok "$PUBLISH_COMMIT"
    log "publication of $RELEASE_ID complete at commit $PUBLISH_COMMIT"
    ;;
  3)
    printf 'superseded\n' >> "$RUN_DIR/publish-state"
    printf '%s\n' "$RELEASE_ID" > "$RUN_DIR/publish-release-id"
    finish_result superseded "$PUBLISH_COMMIT"
    log "publication of $RELEASE_ID reached main at $PUBLISH_COMMIT and a newer verified manifest is already live"
    ;;
  *)
    finish_result unverified "$PUBLISH_COMMIT"
    fail "live verification of $RELEASE_ID failed; the release is on main at $PUBLISH_COMMIT, no rollback was attempted, see $RUN_DIR/work/verify-live"
    ;;
esac
