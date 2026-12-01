#!/bin/bash
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: autorelease/rollback.sh RUN_DIR" >&2
  exit 2
fi
RUN_DIR="$(cd "$1" && pwd)"
PIPELINE_ROOT="$(cd "$(dirname "$0")" && pwd)"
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

require_var() {
  local name="$1"
  [ -n "${!name:-}" ] || fail "$name is not set"
}

require_var ARC_DIST_REPO
require_var ARC_GH_REPO
require_var ARC_RELEASE_KEY_DIR
command -v python3 >/dev/null 2>&1 || fail "python3 is required"
command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v git >/dev/null 2>&1 || fail "git is required"
command -v gh >/dev/null 2>&1 || fail "gh is required"
command -v curl >/dev/null 2>&1 || fail "curl is required"

mkdir -p "$RUN_DIR/logs"
LOG="$RUN_DIR/logs/rollback.log"
log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG"
}

[ -f "$RUN_DIR/release.json" ] || fail "release.json is missing"
BAD_ENGINE="$(jq -r '.engine_serial // empty' "$RUN_DIR/release.json")"
RELEASE_ID="$(jq -r '.release_id // empty' "$RUN_DIR/release.json")"
ENGINE_NAME="$(jq -r '.engine_name // empty' "$RUN_DIR/release.json")"
[ -n "$BAD_ENGINE" ] && [ -n "$RELEASE_ID" ] || fail "release.json is incomplete"

WORK_DIR="$RUN_DIR/work/rollback"
mkdir -p "$WORK_DIR"

payload_rollback_matches() {
  python3 - "$1" "$BAD_ENGINE" <<'PY'
import base64, json, sys
try:
    envelope = json.load(open(sys.argv[1]))
    payload = json.loads(base64.b64decode(envelope["payload"]))
    rollback = payload.get("rollback") or {}
    ok = int(rollback.get("from", 0)) == int(sys.argv[2])
except Exception:
    ok = False
print("yes" if ok else "no")
PY
}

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
        fail "publish-pages workflow failed for rollback commit $commit with conclusion $conclusion"
      fi
    fi
    sleep 10
  done
  fail "timed out waiting for publish-pages workflow for rollback commit $commit"
}

log "fetching $ARC_DIST_REPO"
git -C "$ARC_DIST_REPO" fetch origin >> "$LOG" 2>&1
branch="$(git -C "$ARC_DIST_REPO" symbolic-ref --short HEAD 2>/dev/null || true)"
[ "$branch" = "main" ] || fail "$ARC_DIST_REPO is on ${branch:-no branch}, not main"
ORIGIN_MAIN="$(git -C "$ARC_DIST_REPO" rev-parse origin/main)"
if [ "$(git -C "$ARC_DIST_REPO" rev-parse HEAD)" != "$ORIGIN_MAIN" ] && [ -z "$(git -C "$ARC_DIST_REPO" status --porcelain)" ] \
  && git -C "$ARC_DIST_REPO" merge-base --is-ancestor HEAD origin/main; then
  log "fast-forwarding $ARC_DIST_REPO to origin/main"
  git -C "$ARC_DIST_REPO" merge --ff-only origin/main >> "$LOG" 2>&1
fi
HEAD_NOW="$(git -C "$ARC_DIST_REPO" rev-parse HEAD)"
DIST_CLEAN=0
if git -C "$ARC_DIST_REPO" diff-index --quiet HEAD -- && [ -z "$(git -C "$ARC_DIST_REPO" status --porcelain)" ]; then
  DIST_CLEAN=1
fi
rollback_dirty_allowed() {
  local line path
  [ -f "$WORK_DIR/existing-beta.json" ] && [ -f "$WORK_DIR/existing-stable.json" ] || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    path="${line:3}"
    case "$path" in
      docs/update/v1/beta.json|docs/update/v1/beta.payload.json|docs/update/v1/stable.json|docs/update/v1/stable.payload.json) ;;
      *) return 1 ;;
    esac
  done < <(git -C "$ARC_DIST_REPO" status --porcelain)
}
if [ "$DIST_CLEAN" -ne 1 ]; then
  rollback_dirty_allowed || fail "$ARC_DIST_REPO main is not clean"
fi

MODE="fresh"
ROLLBACK_COMMIT=""
if [ "$HEAD_NOW" != "$ORIGIN_MAIN" ]; then
  ahead_count="$(git -C "$ARC_DIST_REPO" rev-list --count origin/main..HEAD)"
  subject="$(git -C "$ARC_DIST_REPO" log -1 --format=%s HEAD)"
  expected_subject="Roll back Arc Alive $RELEASE_ID engine $BAD_ENGINE"
  if [ "$ahead_count" = "1" ] && [ "$subject" = "$expected_subject" ]; then
    MODE="resume-push"
    ROLLBACK_COMMIT="$HEAD_NOW"
  else
    fail "$ARC_DIST_REPO main does not equal origin/main and is not a resumable rollback commit"
  fi
elif [ "$(payload_rollback_matches "$ARC_DIST_REPO/docs/update/v1/stable.json")" = yes ] && [ "$(payload_rollback_matches "$ARC_DIST_REPO/docs/update/v1/beta.json")" = yes ]; then
  MODE="already-written"
  ROLLBACK_COMMIT="$(git -C "$ARC_DIST_REPO" log -1 --format=%H HEAD -- docs/update/v1/beta.json docs/update/v1/stable.json)"
fi

if [ "$MODE" = "fresh" ]; then
  for channel in beta stable; do
    if [ ! -f "$WORK_DIR/existing-$channel.json" ]; then
      cp "$ARC_DIST_REPO/docs/update/v1/$channel.json" "$WORK_DIR/existing-$channel.json"
    fi
  done
  python3 - "$WORK_DIR" "$BAD_ENGINE" <<'PY'
import base64, json, os, sys

work_dir, bad_text = sys.argv[1], sys.argv[2]
bad_serial = int(bad_text)

def load(path):
    envelope = json.load(open(path))
    return json.loads(base64.b64decode(envelope["payload"]))

def write_json(path, value):
    with open(path, "w") as handle:
        json.dump(value, handle, indent=2, sort_keys=True)
        handle.write("\n")

for channel in ("beta", "stable"):
    payload = load(os.path.join(work_dir, f"existing-{channel}.json"))
    release = payload["release"]
    if int(release["engine"]) != bad_serial:
        raise SystemExit(f"{channel} target engine is {release['engine']}, not rollback source {bad_serial}")
    bad = next((item for item in payload["engines"] if int(item["serial"]) == bad_serial), None)
    if bad is None:
        raise SystemExit(f"{channel} manifest does not describe engine {bad_serial}")
    compatible = set(int(item) for item in bad.get("same_profile_as", []))
    candidates = sorted(
        (item for item in payload["engines"] if int(item["serial"]) < bad_serial),
        key=lambda item: int(item["serial"]),
        reverse=True,
    )
    target = next((item for item in candidates if int(item["serial"]) in compatible), None)
    if target is None:
        raise SystemExit(f"no engine before {bad_serial} is listed in its same_profile_as")
    target_serial = int(target["serial"])
    runtime_serial = int(release["runtime"])
    runtime = next((item for item in payload["runtimes"] if int(item["serial"]) == runtime_serial), None)
    if runtime is None:
        raise SystemExit(f"{channel} manifest does not describe runtime {runtime_serial}")
    notes_path = os.path.join(work_dir, f"notes-{channel}.html")
    with open(notes_path, "w") as handle:
        handle.write(release["notes_html"])
    metadata_paths = {}
    for engine in (bad, target):
        path = os.path.join(work_dir, f"engine-{engine['serial']}-{channel}.json")
        write_json(path, engine)
        metadata_paths[int(engine["serial"])] = path
    runtime_path = os.path.join(work_dir, f"runtime-{runtime_serial}-{channel}.json")
    write_json(runtime_path, runtime)
    description = {
        "channel": channel,
        "release": {
            "id": release["id"],
            "build": int(release["build"]) + 1,
            "title": release["title"],
            "notes_html_file": notes_path,
            "notes_url": release["notes_url"],
            "engine": bad_serial,
            "runtime": runtime_serial,
            "rollout_percent": int(release["rollout_percent"]),
            "critical": bool(release.get("critical", False)),
            "rollout_applies_to_manual_checks": bool(release.get("rollout_applies_to_manual_checks", False)),
        },
        "rollback": {"from": bad_serial, "to": target_serial},
        "engine_assets": [
            {"metadata": metadata_paths[bad_serial], "urls": bad["asset"]["urls"]},
            {"metadata": metadata_paths[target_serial], "urls": target["asset"]["urls"]},
        ],
        "runtime_assets": [
            {"metadata": runtime_path, "urls": runtime["asset"]["urls"]},
        ],
    }
    write_json(os.path.join(work_dir, f"description-{channel}.json"), description)
    write_json(os.path.join(work_dir, f"target-{channel}.json"), {"from": bad_serial, "to": target_serial})
PY

  sign_channel() {
    local channel="$1"
    local output="$ARC_DIST_REPO/docs/update/v1/$channel.json"
    log "dry-running $channel rollback manifest"
    "$ARC_DIST_REPO/scripts/manifest.sh" update \
      --description "$WORK_DIR/description-$channel.json" \
      --existing "$WORK_DIR/existing-$channel.json" \
      --delegation "$ARC_RELEASE_KEY_DIR/delegation.json" \
      --release-key "$ARC_RELEASE_KEY_DIR/release.ed25519.json" \
      --output "$output" \
      --dry-run > "$WORK_DIR/sign-$channel-dry.json" 2>> "$LOG"
    log "signing $channel rollback manifest"
    "$ARC_DIST_REPO/scripts/manifest.sh" update \
      --description "$WORK_DIR/description-$channel.json" \
      --existing "$WORK_DIR/existing-$channel.json" \
      --delegation "$ARC_RELEASE_KEY_DIR/delegation.json" \
      --release-key "$ARC_RELEASE_KEY_DIR/release.ed25519.json" \
      --output "$output" > "$WORK_DIR/sign-$channel.json" 2>> "$LOG"
    "$ARC_DIST_REPO/scripts/publish-plan.sh" \
      --envelope "$output" \
      --payload "$ARC_DIST_REPO/docs/update/v1/$channel.payload.json" \
      --notes-html "$WORK_DIR/notes-$channel.html" \
      --output-dir "$ARC_DIST_REPO" > "$WORK_DIR/plan-$channel.json" 2>> "$LOG"
  }

  sign_channel beta
  sign_channel stable

  git -C "$ARC_DIST_REPO" add \
    docs/update/v1/beta.json \
    docs/update/v1/beta.payload.json \
    docs/update/v1/stable.json \
    docs/update/v1/stable.payload.json
  cat > "$WORK_DIR/commit-message.txt" <<EOF
Roll back Arc Alive $RELEASE_ID engine $BAD_ENGINE

Publish an emergency rollback from engine $BAD_ENGINE ($ENGINE_NAME) to the previous compatible engine on beta and stable. Release target and build ordering stay monotonic; clients treat the rollback source as held and return to the compatible previous engine.
EOF
  git -C "$ARC_DIST_REPO" commit -F "$WORK_DIR/commit-message.txt" >> "$LOG" 2>&1
  ROLLBACK_COMMIT="$(git -C "$ARC_DIST_REPO" rev-parse HEAD)"
fi

if [ "$MODE" = "fresh" ] || [ "$MODE" = "resume-push" ]; then
  log "pushing rollback commit"
  git -C "$ARC_DIST_REPO" push origin "$ROLLBACK_COMMIT:refs/heads/main" >> "$LOG" 2>&1
fi

[ -n "$ROLLBACK_COMMIT" ] || ROLLBACK_COMMIT="$(git -C "$ARC_DIST_REPO" rev-parse HEAD)"
log "waiting for publish-pages at rollback commit $ROLLBACK_COMMIT"
wait_for_workflow "$ROLLBACK_COMMIT"

verify_live_rollback() {
  local channel nonce verified rollback_json from_serial
  for channel in stable beta; do
    nonce="$(date +%s)-$$"
    if ! curl -fsSL --connect-timeout 10 --max-time 30 -o "$WORK_DIR/live-$channel.json" "https://arc.axu.dev/update/v1/$channel.json?cache_bust=$nonce" 2>/dev/null; then
      echo "could not fetch live $channel manifest" >&2
      return 1
    fi
    verified="$WORK_DIR/live-$channel.verified.json"
    if ! "$ARC_DIST_REPO/scripts/release-tool.sh" publish verify-envelope --envelope "$WORK_DIR/live-$channel.json" --channel "$channel" > "$verified" 2> "$WORK_DIR/live-$channel.verifier.log"; then
      echo "client verifier rejected live $channel rollback manifest" >&2
      return 1
    fi
    rollback_json="$(jq -c '.payload.rollback // empty' "$verified")"
    from_serial="$(jq -r '.payload.rollback.from // empty' "$verified")"
    if [ -z "$rollback_json" ] || [ "$from_serial" != "$BAD_ENGINE" ]; then
      echo "live $channel manifest does not carry the rollback directive" >&2
      return 1
    fi
  done
}

DEADLINE=$(( $(date +%s) + ${ARC_VERIFY_TIMEOUT:-900} ))
while true; do
  if verify_live_rollback > "$WORK_DIR/last-verify.log" 2>&1; then
    log "live rollback manifests verified"
    exit 0
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    tail -n 1 "$WORK_DIR/last-verify.log" >&2 || true
    exit 1
  fi
  sleep "${ARC_VERIFY_INTERVAL:-15}"
done
