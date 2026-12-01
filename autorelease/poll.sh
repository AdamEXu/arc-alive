#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib/common.sh
# shellcheck disable=SC1091
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

usage() {
  echo "usage: $0 [--dry-run]" >&2
}

dry_run=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
  shift
done

if [[ "$dry_run" == 1 ]]; then
  ARC_NOTIFY_DRY_RUN=1
  ARC_SKIP_HEARTBEAT=1
  ARC_SKIP_TOKEN_CHECK="${ARC_SKIP_TOKEN_CHECK:-1}"
  export ARC_NOTIFY_DRY_RUN ARC_SKIP_HEARTBEAT ARC_SKIP_TOKEN_CHECK
fi

decision() {
  printf '%s\n' "$*"
}

write_last_check() {
  local decision_text="$1" target="${2:-}" live="${3:-}"
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  jq -n \
    --arg time "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    --arg decision "$decision_text" \
    --arg target "$target" \
    --arg live "$live" \
    '{time:$time, decision:$decision, target:$target, live:$live}' \
    > "$ARC_STATE_DIR/last-check.json.tmp.$$"
  mv "$ARC_STATE_DIR/last-check.json.tmp.$$" "$ARC_STATE_DIR/last-check.json"
}

network_failure() {
  local what="$1" count_file count now last_notify
  decision "network failure while reading $what; keeping the pending state unchanged"
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  count_file="$ARC_STATE_DIR/network-failures"
  count="$(cat "$count_file" 2>/dev/null || echo 0)"
  [[ "$count" =~ ^[0-9]+$ ]] || count=0
  count=$((count + 1))
  printf '%s\n' "$count" > "$count_file"
  now="$(date +%s)"
  last_notify="$(cat "$ARC_STATE_DIR/network-failure-notified-at" 2>/dev/null || echo 0)"
  [[ "$last_notify" =~ ^[0-9]+$ ]] || last_notify=0
  if (( count >= 6 && now - last_notify >= 86400 )); then
    arc_notify high "Arc Alive autorelease polling is failing" "The poll has failed $count consecutive times. Last failure: $what. No build or publish step has run."
    printf '%s\n' "$now" > "$ARC_STATE_DIR/network-failure-notified-at"
  fi
}

clear_network_failures() {
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  printf '0\n' > "$ARC_STATE_DIR/network-failures"
  rm -f "$ARC_STATE_DIR/network-failure-notified-at"
}

write_pending() {
  local release_json="$1" live_version="$2" status="$3" tmp
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  tmp="$ARC_STATE_DIR/pending/pending-target.json.$$"
  jq --arg live "$live_version" --arg status "$status" --arg detected_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    '{version:.version, previous_version:.previous_version, milestone:.milestone, chromium_hash:.hashes.chromium, time:.time, live_version:$live, status:$status, detected_at:$detected_at}' \
    "$release_json" > "$tmp"
  mv "$tmp" "$ARC_STATE_DIR/pending/target.json"
  cp "$ARC_STATE_DIR/pending/target.json" "$ARC_STATE_DIR/pending-target.json"
}

clear_pending_if_target() {
  local target="$1" current
  [[ "$dry_run" == 1 ]] && return 0
  current="$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-target.json" 2>/dev/null || true)"
  if [[ "$current" == "$target" ]]; then
    rm -f "$ARC_STATE_DIR/pending-target.json" "$ARC_STATE_DIR/pending/target.json"
  fi
}

check_token_health() {
  [[ "${ARC_SKIP_TOKEN_CHECK:-0}" == 1 ]] && return 0
  local now last out
  now="$(date +%s)"
  last="$(cat "$ARC_STATE_DIR/token-check-at" 2>/dev/null || echo 0)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if (( now - last < 86400 )); then
    return 0
  fi
  if [[ "$dry_run" == 1 ]]; then
    decision "would check claude authentication"
    return 0
  fi
  arc_ensure_state_dirs
  out="$ARC_STATE_DIR/token-check.out"
  if [[ ! -x "$ARC_CLAUDE" ]] || ! arc_run_with_timeout 30 "$ARC_CLAUDE" auth status > "$out" 2>&1 || ! jq -e '.loggedIn == true' "$out" >/dev/null 2>&1; then
    arc_notify urgent "Arc Alive autorelease claude authentication is broken" "The daily non-interactive claude auth check failed on Side B. Renew the token with claude setup-token and store it in ~/.arc-autorelease/claude-token mode 600, or sign in again. The automatic fixer cannot run until this is fixed."
  fi
  printf '%s\n' "$now" > "$ARC_STATE_DIR/token-check-at"
}

maybe_notify_milestone() {
  local milestone="$1" now last file
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  file="$ARC_STATE_DIR/milestone-$milestone-notified-at"
  now="$(date +%s)"
  last="$(cat "$file" 2>/dev/null || echo 0)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if (( now - last >= 86400 )); then
    arc_notify high "Arc Alive milestone $milestone needs a manual update" "Chrome Stable for Mac moved to milestone $milestone. The autonomous pipeline only handles same-milestone point releases, so no build was started."
    printf '%s\n' "$now" > "$file"
  fi
}

maybe_notify_missing_engine() {
  local now last file
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  file="$ARC_STATE_DIR/missing-engine-notified-at"
  now="$(date +%s)"
  last="$(cat "$file" 2>/dev/null || echo 0)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if (( now - last >= 86400 )); then
    arc_notify high "Arc Alive release engine worktree is missing" "The Chromium release checkout exists at $ARC_CHROMIUM_SRC, but the release engine worktree is missing at $ARC_ENGINE_REPO. The pending target stays unpublished."
    printf '%s\n' "$now" > "$file"
  fi
}

release_file=""
live_file=""
cleanup_files=()
cleanup() {
  local f
  if ((${#cleanup_files[@]})); then
    for f in "${cleanup_files[@]}"; do
      rm -f "$f"
    done
  fi
}
trap cleanup EXIT

if [[ -n "${ARC_RELEASES_JSON_FILE:-}" ]]; then
  release_file="$ARC_RELEASES_JSON_FILE"
else
  release_file="$(mktemp "${TMPDIR:-/tmp}/arc-releases.XXXXXX")"
  cleanup_files+=("$release_file")
  if ! curl -fsS --max-time 30 'https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Mac&num=1' > "$release_file"; then
    network_failure "the Chrome Stable release feed"
    exit 0
  fi
fi

if ! jq -e 'type == "array" and length > 0 and .[0].version and .[0].milestone' "$release_file" >/dev/null 2>&1; then
  network_failure "the Chrome Stable release feed format"
  exit 0
fi

target_version="$(jq -r '.[0].version' "$release_file")"
target_milestone="$(jq -r '.[0].milestone' "$release_file")"

if [[ -n "${ARC_LIVE_JSON_FILE:-}" ]]; then
  live_file="$ARC_LIVE_JSON_FILE"
else
  live_file="$(mktemp "${TMPDIR:-/tmp}/arc-live.XXXXXX")"
  cleanup_files+=("$live_file")
  if ! curl -fsS --max-time 30 'https://arc.axu.dev/update/v1/stable.json' > "$live_file"; then
    network_failure "the live Arc Alive stable manifest"
    exit 0
  fi
fi

live_info=""
if ! live_info="$(arc_live_engine_info "$live_file" 2>/dev/null)"; then
  network_failure "the live Arc Alive stable manifest format"
  exit 0
fi
live_version="$(printf '%s' "$live_info" | cut -f1)"
live_name="$(printf '%s' "$live_info" | cut -f2)"
live_milestone="$(arc_version_milestone "$live_version")"

if [[ ! "$target_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || ! "$live_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || ! "$target_milestone" =~ ^[0-9]+$ ]]; then
  network_failure "the Chrome Stable or live manifest version format"
  exit 0
fi

clear_network_failures
check_token_health

if [[ "$dry_run" != 1 ]]; then
  arc_send_heartbeat || true
fi

cmp="$(arc_version_cmp "$target_version" "$live_version")"
if (( cmp <= 0 )); then
  clear_pending_if_target "$target_version"
  write_last_check "live manifest is current" "$target_version" "$live_version"
  decision "no action: Chrome Stable $target_version is not newer than the live engine $live_version ($live_name)"
  exit 0
fi

if [[ "$target_milestone" != "$live_milestone" ]]; then
  write_pending <(jq '.[0]' "$release_file") "$live_version" "manual-milestone"
  write_last_check "manual milestone update required" "$target_version" "$live_version"
  if (( target_milestone > live_milestone )); then
    maybe_notify_milestone "$target_milestone"
    decision "manual update required: Chrome Stable $target_version is milestone $target_milestone, live engine is $live_version milestone $live_milestone"
  else
    decision "no action: Chrome Stable milestone $target_milestone is older than live milestone $live_milestone"
  fi
  exit 0
fi

write_pending <(jq '.[0]' "$release_file") "$live_version" "pending"

if [[ ! -d "$ARC_CHROMIUM_SRC" ]]; then
  write_last_check "pending; T9 Chromium checkout is absent" "$target_version" "$live_version"
  decision "pending: Chromium $target_version is newer than $live_version, but $ARC_CHROMIUM_SRC is absent"
  exit 0
fi

if [[ ! -d "$ARC_ENGINE_REPO/.git" && ! -f "$ARC_ENGINE_REPO/.git" ]]; then
  write_last_check "pending; release engine worktree is absent" "$target_version" "$live_version"
  maybe_notify_missing_engine
  decision "pending: release engine worktree $ARC_ENGINE_REPO is absent"
  exit 0
fi

lock_status=0
arc_lock_status "$ARC_STATE_DIR/run.lock" "run.sh" || lock_status=$?
if [[ "$lock_status" -eq 0 ]]; then
  write_last_check "run already active" "$target_version" "$live_version"
  decision "run already active for a pending target"
  exit 0
fi
if [[ "$lock_status" -eq 2 ]]; then
  arc_lock_cleanup_stale "$ARC_STATE_DIR/run.lock" || true
fi

run_dir="$ARC_STATE_DIR/runs/$target_version"
run_state="$run_dir/state"
run_status="$(arc_state_get "$run_state" status)"
retry_after="$(arc_state_get "$run_state" retry_after)"
now="$(date +%s)"
[[ "$retry_after" =~ ^[0-9]+$ ]] || retry_after=0
if [[ "$run_status" == "done" ]]; then
  write_last_check "run done; waiting for live manifest to catch up" "$target_version" "$live_version"
  decision "run for $target_version is done; waiting for the live manifest to catch up"
  exit 0
fi
if [[ "$run_status" == failed ]] && (( retry_after > now )); then
  wait_seconds=$((retry_after - now))
  write_last_check "failed run is waiting for retry" "$target_version" "$live_version"
  decision "failed run for $target_version waits $wait_seconds more seconds before retry"
  exit 0
fi

if [[ "$dry_run" == 1 ]]; then
  write_last_check "would launch run" "$target_version" "$live_version"
  decision "would launch: /usr/bin/caffeinate -i $ARC_AUTORELEASE_ROOT/run.sh $target_version"
  exit 0
fi

mkdir -p "$run_dir/logs"
write_last_check "launching run" "$target_version" "$live_version"
nohup /usr/bin/caffeinate -i "$ARC_AUTORELEASE_ROOT/run.sh" "$target_version" >> "$run_dir/logs/launch.log" 2>&1 < /dev/null &
decision "launched run for Chromium $target_version"
