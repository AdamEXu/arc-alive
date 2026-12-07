#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib/common.sh
# shellcheck disable=SC1091
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"
# shellcheck source=lib/claude.sh
# shellcheck disable=SC1091
source "$ARC_AUTORELEASE_ROOT/lib/claude.sh"
# shellcheck source=lib/ublock.sh
# shellcheck disable=SC1091
source "$ARC_AUTORELEASE_ROOT/lib/ublock.sh"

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
  ARC_SKIP_WATCHDOG_CHECK="${ARC_SKIP_WATCHDOG_CHECK:-1}"
  ARC_SKIP_UBLOCK_CHECK="${ARC_SKIP_UBLOCK_CHECK:-1}"
  export ARC_NOTIFY_DRY_RUN ARC_SKIP_HEARTBEAT ARC_SKIP_TOKEN_CHECK ARC_SKIP_WATCHDOG_CHECK ARC_SKIP_UBLOCK_CHECK
fi

DAY=86400

decision() {
  printf '%s\n' "$*"
}

cleanup_files=()
on_exit() {
  local rc=$? f
  set +e
  if ((${#cleanup_files[@]})); then
    for f in "${cleanup_files[@]}"; do
      rm -f "$f"
    done
  fi
  [[ "$dry_run" == 1 ]] && return 0
  if [[ "$rc" == 0 ]]; then
    arc_send_heartbeat || echo "warning: could not update the AUTORELEASE_HEARTBEAT variable" >&2
  else
    arc_ensure_state_dirs
    arc_notify_throttled poll-crash 21600 high "Arc Alive autorelease poll is crashing" \
      "poll.sh exited with status $rc on Side B, so no release can start. See ~/.arc-autorelease/logs/poll.stderr.log. The heartbeat is withheld until a poll completes." || true
  fi
}
trap on_exit EXIT

now_epoch() {
  date +%s
}

read_epoch_file() {
  local value
  value="$(cat "$1" 2>/dev/null || echo 0)"
  [[ "$value" =~ ^[0-9]+$ ]] || value=0
  printf '%s\n' "$value"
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
  local what="$1" count_file count
  decision "network failure while reading $what; keeping the pending state unchanged"
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  count_file="$ARC_STATE_DIR/network-failures"
  count="$(read_epoch_file "$count_file")"
  count=$((count + 1))
  printf '%s\n' "$count" > "$count_file"
  if (( count >= 6 )); then
    arc_notify_throttled network "$DAY" high "Arc Alive autorelease polling is failing" \
      "The poll has failed $count consecutive times. Last failure: $what. No build or publish step has run." || true
  fi
}

clear_network_failures() {
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  printf '0\n' > "$ARC_STATE_DIR/network-failures"
  arc_clear_throttle network
}

check_power_source() {
  [[ "$dry_run" == 1 ]] && return 0
  local source_line flag="$ARC_STATE_DIR/on-battery-notified"
  source_line="$(pmset -g ps 2>/dev/null | head -1 || true)"
  if [[ "$source_line" == *"Battery Power"* ]]; then
    if [[ ! -f "$flag" ]]; then
      if arc_notify high "Side B is running on battery" \
        "Side B is drawing from battery power. caffeinate -s only prevents sleep on AC power, so the autorelease pipeline will stall when the Mac sleeps. Reconnect power."; then
        date +%s > "$flag"
      fi
    fi
  elif [[ -n "$source_line" ]]; then
    rm -f "$flag"
  fi
}

check_claude_health() {
  [[ "${ARC_SKIP_TOKEN_CHECK:-0}" == 1 ]] && return 0
  local now last out
  now="$(now_epoch)"
  last="$(read_epoch_file "$ARC_STATE_DIR/token-check-at")"
  (( now - last >= DAY )) || return 0
  arc_ensure_state_dirs
  out="$ARC_STATE_DIR/token-check.out"
  if ! arc_claude_health_check "$out"; then
    arc_notify urgent "Arc Alive autorelease cannot run claude" \
      "The daily unattended claude check failed on Side B (same model, effort and flags as the fixer). Renew the token with claude setup-token and store it in ~/.arc-autorelease/claude-token mode 600, or check the claude CLI. The automatic fixer cannot run until this is fixed. Output: $(arc_tail_log "$out" 6)" || true
  fi
  printf '%s\n' "$now" > "$ARC_STATE_DIR/token-check-at"
}

iso_to_epoch() {
  date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null
}

check_watchdog_workflow() {
  [[ "${ARC_SKIP_WATCHDOG_CHECK:-0}" == 1 ]] && return 0
  local now last err state runs status conclusion created created_epoch age wf="$ARC_WATCHDOG_WORKFLOW"
  now="$(now_epoch)"
  last="$(read_epoch_file "$ARC_STATE_DIR/watchdog-check-at")"
  (( now - last >= DAY )) || return 0
  arc_ensure_state_dirs
  err="$ARC_STATE_DIR/watchdog-check.err"
  if ! state="$(arc_run_with_timeout 30 gh api "repos/$ARC_GH_REPO/actions/workflows/$wf" --jq .state 2>"$err")"; then
    if grep -qiE 'not found|404' "$err"; then
      arc_notify high "Arc Alive watchdog workflow is missing" \
        "Side B could not find .github/workflows/$wf in $ARC_GH_REPO, so nothing watches Side B from GitHub." || true
      printf '%s\n' "$now" > "$ARC_STATE_DIR/watchdog-check-at"
    fi
    return 0
  fi
  if [[ "$state" != active ]]; then
    if arc_run_with_timeout 30 gh workflow enable "$wf" -R "$ARC_GH_REPO" >>"$err" 2>&1; then
      arc_notify default "Arc Alive watchdog workflow re-enabled" "The GitHub watchdog workflow was $state; Side B enabled it again." || true
    else
      arc_notify high "Arc Alive watchdog workflow is disabled" "The GitHub watchdog workflow is $state and Side B could not enable it: $(arc_tail_log "$err" 3)" || true
    fi
  fi
  if ! runs="$(arc_run_with_timeout 30 gh api "repos/$ARC_GH_REPO/actions/workflows/$wf/runs?per_page=1" \
      --jq '.workflow_runs[0] // empty | [.status, (.conclusion // "none"), .created_at] | @tsv' 2>>"$err")"; then
    return 0
  fi
  if [[ -z "$runs" ]]; then
    arc_notify high "Arc Alive watchdog has never run" "The GitHub watchdog workflow $wf has no runs in $ARC_GH_REPO." || true
  else
    IFS=$'\t' read -r status conclusion created <<<"$runs"
    created_epoch="$(iso_to_epoch "$created" || echo 0)"
    age=$((now - created_epoch))
    if (( age > 21600 )); then
      arc_notify high "Arc Alive watchdog is not running" \
        "The last GitHub watchdog run started $((age / 3600))h ago ($created). It should run every two hours." || true
    elif [[ "$status" == completed && "$conclusion" != success ]]; then
      arc_notify high "Arc Alive watchdog run failed" "The last GitHub watchdog run ($created) finished with $conclusion." || true
    fi
  fi
  printf '%s\n' "$now" > "$ARC_STATE_DIR/watchdog-check-at"
}

check_ublock_health() {
  [[ "${ARC_SKIP_UBLOCK_CHECK:-0}" == 1 ]] && return 0
  local now last out failures status=0
  now="$(now_epoch)"
  last="$(read_epoch_file "$ARC_STATE_DIR/ublock-check-at")"
  (( now - last >= DAY )) || return 0
  arc_ensure_state_dirs
  out="$ARC_STATE_DIR/ublock-check.out"
  arc_run_with_timeout 180 "$ARC_AUTORELEASE_ROOT/ublock-check.sh" > "$out" 2>&1 || status=$?
  if [[ "$status" == 0 ]]; then
    rm -f "$ARC_STATE_DIR/ublock-check-failures"
    printf '%s\n' "$now" > "$ARC_STATE_DIR/ublock-check-at"
    return 0
  fi
  failures="$(read_epoch_file "$ARC_STATE_DIR/ublock-check-failures")"
  failures=$((failures + 1))
  printf '%s\n' "$failures" > "$ARC_STATE_DIR/ublock-check-failures"
  printf '%s\n' "$((now - DAY + 3600))" > "$ARC_STATE_DIR/ublock-check-at"
  if (( failures >= 3 )); then
    arc_notify_throttled ublock-check "$DAY" high "Arc Alive uBlock Origin check failed" \
      "The check of the stable uBlock Origin GitHub release failed $failures times in a row on Side B; it retries hourly. The Chromium release pipeline is unaffected. Output: $(arc_tail_log "$out" 6)" || true
  fi
}

write_pending() {
  local release_json="$1" live_version="$2" status="$3" tmp detected_at existing_version
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  detected_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  existing_version="$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-target.json" 2>/dev/null || true)"
  if [[ -n "$existing_version" && "$existing_version" == "$(jq -r '.version' "$release_json")" ]]; then
    detected_at="$(jq -r '.detected_at // empty' "$ARC_STATE_DIR/pending-target.json" 2>/dev/null || true)"
    [[ -n "$detected_at" ]] || detected_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  fi
  tmp="$ARC_STATE_DIR/pending/pending-target.json.$$"
  jq --arg live "$live_version" --arg status "$status" --arg detected_at "$detected_at" \
    '{version:.version, previous_version:.previous_version, milestone:.milestone, chromium_hash:.hashes.chromium, time:.time, live_version:$live, status:$status, detected_at:$detected_at}' \
    "$release_json" > "$tmp"
  mv "$tmp" "$ARC_STATE_DIR/pending/target.json"
  cp "$ARC_STATE_DIR/pending/target.json" "$ARC_STATE_DIR/pending-target.json"
}

pending_age() {
  local detected epoch
  detected="$(jq -r '.detected_at // empty' "$ARC_STATE_DIR/pending-target.json" 2>/dev/null || true)"
  epoch="$(iso_to_epoch "$detected" || now_epoch)"
  echo $(( $(now_epoch) - epoch ))
}

clear_pending_if_target() {
  local target="$1" current
  [[ "$dry_run" == 1 ]] && return 0
  current="$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-target.json" 2>/dev/null || true)"
  if [[ "$current" == "$target" ]]; then
    rm -f "$ARC_STATE_DIR/pending-target.json" "$ARC_STATE_DIR/pending/target.json"
  fi
  arc_clear_throttle t9-absent
  arc_clear_throttle disk
  arc_clear_throttle not-live
}

notify_blocked() {
  local key="$1" interval="$2" title="$3" message="$4"
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  arc_notify_throttled "$key" "$interval" high "$title" "$message" || true
}

maybe_notify_milestone() {
  local milestone="$1"
  notify_blocked "milestone-$milestone" "$DAY" "Arc Alive milestone $milestone needs a manual update" \
    "Chrome Stable for Mac moved to milestone $milestone. The autonomous pipeline only handles same-milestone point releases, so no build was started."
}

recover_stale_lock() {
  local lockdir="$1" pgid run_version
  pgid="$(cat "$lockdir/pgid" 2>/dev/null || true)"
  run_version="$(cat "$lockdir/version" 2>/dev/null || true)"
  if [[ "$dry_run" == 1 ]]; then
    decision "would recover the stale run lock (process group ${pgid:-unknown})"
    return 0
  fi
  arc_reap_process_group "$pgid" || true
  arc_lock_cleanup_stale "$lockdir" || true
  arc_notify default "Arc Alive autorelease run was interrupted" \
    "The run for Chromium ${run_version:-unknown} stopped without releasing its lock (crash, kill or reboot). Side B cleared the lock and resumes it from its last completed step." || true
}

launch_run() {
  local version="$1" live="$2" ublock="${3:-}" key="$1" dir launched_at started_at launch_failures args=()
  if [[ -n "$ublock" ]]; then
    key="$version-ublock-$ublock"
  fi
  dir="$ARC_STATE_DIR/runs/$key"
  mkdir -p "$dir/logs"
  launched_at="$(read_epoch_file "$dir/launched-at")"
  started_at="$(arc_state_get "$dir/state" started_at)"
  [[ "$started_at" =~ ^[0-9]+$ ]] || started_at=0
  launch_failures="$(read_epoch_file "$dir/launch-failures")"
  if (( launched_at > 0 && started_at < launched_at )); then
    launch_failures=$((launch_failures + 1))
    if (( launch_failures >= 2 )); then
      arc_notify_throttled launch-failure 21600 high "Arc Alive autorelease run does not start" \
        "run.sh for Chromium $version exited before taking its lock $launch_failures times in a row. Last launch log lines: $(arc_tail_log "$dir/logs/launch.log" 8)" || true
    fi
  else
    launch_failures=0
  fi
  printf '%s\n' "$launch_failures" > "$dir/launch-failures"
  now_epoch > "$dir/launched-at"
  write_last_check "launching run" "$version" "$live"
  args=("$ARC_AUTORELEASE_ROOT/run.sh" "$version")
  if [[ -n "$ublock" ]]; then
    args+=(--ublock-version "$ublock")
  fi
  set -m
  nohup "${args[@]}" >> "$dir/logs/launch.log" 2>&1 < /dev/null &
  set +m
  if [[ -n "$ublock" ]]; then
    decision "launched run for Chromium $version with uBlock Origin $ublock (pid $!)"
  else
    decision "launched run for Chromium $version (pid $!)"
  fi
}

resume_unpushed_engine() {
  local state dir version ublock steps status retry_after now lock_status
  for state in "$ARC_STATE_DIR"/runs/*/state; do
    [[ -f "$state" ]] || continue
    dir="$(dirname "$state")"
    version="$(jq -r '.version // empty' "$dir/target.json" 2>/dev/null || true)"
    arc_is_version "$version" || continue
    ublock="$(jq -r '.ublock_version // empty' "$dir/target.json" 2>/dev/null || true)"
    steps=" $(arc_state_get "$state" completed_steps) "
    [[ "$steps" == *" publish "* && "$steps" != *" engine_push "* ]] || continue
    status="$(arc_state_get "$state" status)"
    [[ "$status" == failed || "$status" == in_progress ]] || continue
    lock_status=0
    arc_lock_status "$ARC_STATE_DIR/run.lock" "run.sh" || lock_status=$?
    if [[ "$lock_status" -eq 0 ]]; then
      write_last_check "run already active" "$version" "$live_version"
      decision "run already active; the published run for $version has not pushed its engine commits yet"
      exit 0
    fi
    now="$(now_epoch)"
    retry_after="$(arc_state_get "$state" retry_after)"
    [[ "$retry_after" =~ ^[0-9]+$ ]] || retry_after=0
    if [[ "$status" == failed ]] && (( retry_after > now )); then
      decision "published run for $version waits $((retry_after - now)) more seconds before retrying its engine push"
      unpushed_waiting=1
      continue
    fi
    if [[ ! -d "$ARC_ENGINE_REPO/.git" && ! -f "$ARC_ENGINE_REPO/.git" ]]; then
      decision "published run for $version cannot push its engine commits: $ARC_ENGINE_REPO is absent"
      unpushed_waiting=1
      continue
    fi
    if [[ "$dry_run" == 1 ]]; then
      write_last_check "would resume engine push" "$version" "$live_version"
      decision "would resume the published run for $version at engine_push: $ARC_AUTORELEASE_ROOT/run.sh $version"
      exit 0
    fi
    if [[ "$lock_status" -eq 2 ]]; then
      recover_stale_lock "$ARC_STATE_DIR/run.lock"
    fi
    launch_run "$version" "$live_version" "$ublock"
    decision "resumed the published run for $version at engine_push"
    exit 0
  done
}

release_file=""
live_file=""

check_power_source

if [[ -n "${ARC_RELEASES_JSON_FILE:-}" ]]; then
  release_file="$ARC_RELEASES_JSON_FILE"
else
  release_file="$(mktemp "${TMPDIR:-/tmp}/arc-releases.XXXXXX")"
  cleanup_files+=("$release_file")
  if ! curl -fsS --max-time 30 "$ARC_CHROME_RELEASES_URL" > "$release_file"; then
    network_failure "the Chrome Stable release feed"
    exit 0
  fi
fi

if ! jq -e 'type == "array" and length > 0 and .[0].version and .[0].milestone' "$release_file" >/dev/null 2>&1; then
  network_failure "the Chrome Stable release feed format"
  exit 0
fi

release_one="$(mktemp "${TMPDIR:-/tmp}/arc-release-one.XXXXXX")"
cleanup_files+=("$release_one")
jq '.[0]' "$release_file" > "$release_one"
target_version="$(jq -r '.[0].version' "$release_file")"
target_milestone="$(jq -r '.[0].milestone' "$release_file")"

if [[ -n "${ARC_LIVE_JSON_FILE:-}" ]]; then
  live_file="$ARC_LIVE_JSON_FILE"
else
  live_file="$(mktemp "${TMPDIR:-/tmp}/arc-live.XXXXXX")"
  cleanup_files+=("$live_file")
  if ! curl -fsS --max-time 30 "$ARC_LIVE_MANIFEST_URL" > "$live_file"; then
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

if ! arc_is_version "$target_version" || ! arc_is_version "$live_version" || [[ ! "$target_milestone" =~ ^[0-9]+$ ]]; then
  network_failure "the Chrome Stable or live manifest version format"
  exit 0
fi

clear_network_failures
if [[ "$dry_run" != 1 ]]; then
  check_claude_health
  check_watchdog_workflow
  check_ublock_health
fi

unpushed_waiting=0
resume_unpushed_engine

ublock_pending_version=""
if [[ -f "$ARC_STATE_DIR/pending-ublock.json" ]]; then
  candidate_ublock="$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-ublock.json" 2>/dev/null || true)"
  if arc_ublock_version_valid "$candidate_ublock"; then
    ublock_pending_version="$candidate_ublock"
  else
    decision "ignoring invalid pending uBlock Origin version ${candidate_ublock:-empty}"
  fi
fi

cmp="$(arc_version_cmp "$target_version" "$live_version")"
content_ublock=""
if (( cmp <= 0 )); then
  clear_pending_if_target "$target_version"
  if (( cmp == 0 )) && [[ -n "$ublock_pending_version" && "$unpushed_waiting" == 1 ]]; then
    write_last_check "uBlock Origin update waits for an engine push" "$target_version" "$live_version"
    decision "uBlock Origin $ublock_pending_version waits until the published run pushes its engine commits"
    exit 0
  elif (( cmp == 0 )) && [[ -n "$ublock_pending_version" ]]; then
    content_ublock="$ublock_pending_version"
    write_last_check "uBlock Origin update pending" "$target_version" "$live_version"
    decision "uBlock Origin $content_ublock is pending for the current Chromium $live_version"
  else
    write_last_check "live manifest is current" "$target_version" "$live_version"
    decision "no action: Chrome Stable $target_version is not newer than the live engine $live_version ($live_name)"
    exit 0
  fi
elif [[ "$target_milestone" != "$live_milestone" ]]; then
  write_pending "$release_one" "$live_version" "manual-milestone"
  write_last_check "manual milestone update required" "$target_version" "$live_version"
  if (( target_milestone > live_milestone )); then
    maybe_notify_milestone "$target_milestone"
    decision "manual update required: Chrome Stable $target_version is milestone $target_milestone, live engine is $live_version milestone $live_milestone"
  else
    decision "no action: Chrome Stable milestone $target_milestone is older than live milestone $live_milestone"
  fi
  exit 0
fi

if [[ -z "$content_ublock" ]]; then
  write_pending "$release_one" "$live_version" "pending"
fi

lockdir="$ARC_STATE_DIR/run.lock"
lock_status=0
arc_lock_status "$lockdir" "run.sh" || lock_status=$?
if [[ "$lock_status" -eq 0 ]]; then
  write_last_check "run already active" "$target_version" "$live_version"
  decision "run already active for a pending target"
  exit 0
fi
if [[ "$lock_status" -eq 2 ]]; then
  recover_stale_lock "$lockdir"
fi

run_key="$target_version"
if [[ -n "$content_ublock" ]]; then
  run_key="$target_version-ublock-$content_ublock"
fi
run_dir="$ARC_STATE_DIR/runs/$run_key"
run_state="$run_dir/state"
run_status="$(arc_state_get "$run_state" status)"
retry_after="$(arc_state_get "$run_state" retry_after)"
now="$(now_epoch)"
[[ "$retry_after" =~ ^[0-9]+$ ]] || retry_after=0
if [[ -n "$content_ublock" ]] && [[ "$run_status" == "done" || "$run_status" == superseded ]]; then
  write_last_check "uBlock Origin run $run_status" "$target_version" "$live_version"
  decision "no action: the uBlock Origin $content_ublock run for Chromium $target_version is $run_status"
  exit 0
fi
if [[ "$run_status" == "done" || "$run_status" == superseded ]]; then
  done_at="$(arc_state_get "$run_state" done_at)"
  [[ "$done_at" =~ ^[0-9]+$ ]] || done_at="$now"
  write_last_check "run $run_status; waiting for live manifest to catch up" "$target_version" "$live_version"
  if (( now - done_at > 10800 )); then
    notify_blocked not-live "$DAY" "Arc Alive $target_version finished but is not live" \
      "The run for Chromium $target_version ended as $run_status $(( (now - done_at) / 3600 ))h ago, but the live stable manifest still serves $live_version. Check GitHub Pages and the publish log in $run_dir/logs."
  fi
  decision "run for $target_version is $run_status; waiting for the live manifest to catch up"
  exit 0
fi
if [[ "$run_status" == failed ]] && (( retry_after > now )); then
  wait_seconds=$((retry_after - now))
  write_last_check "failed run is waiting for retry" "$target_version" "$live_version"
  decision "failed run for $target_version waits $wait_seconds more seconds before retry"
  exit 0
fi

if [[ ! -d "$ARC_CHROMIUM_SRC" ]]; then
  write_last_check "pending; T9 Chromium checkout is absent" "$target_version" "$live_version"
  if (( $(pending_age) >= 1800 )); then
    notify_blocked t9-absent 43200 "Arc Alive $target_version is waiting for the T9 SSD" \
      "Chrome Stable $target_version is newer than the live engine $live_version, but $ARC_CHROMIUM_SRC is not mounted on Side B. Plug the T9 SSD into Side B to let the release run."
  fi
  decision "pending: Chromium $target_version is newer than $live_version, but $ARC_CHROMIUM_SRC is absent"
  exit 0
fi
[[ "$dry_run" == 1 ]] || arc_clear_throttle t9-absent

if [[ ! -d "$ARC_ENGINE_REPO/.git" && ! -f "$ARC_ENGINE_REPO/.git" ]]; then
  write_last_check "pending; release engine worktree is absent" "$target_version" "$live_version"
  notify_blocked missing-engine "$DAY" "Arc Alive release engine worktree is missing" \
    "The Chromium release checkout exists at $ARC_CHROMIUM_SRC, but the release engine worktree is missing at $ARC_ENGINE_REPO. The pending target $target_version stays unpublished."
  decision "pending: release engine worktree $ARC_ENGINE_REPO is absent"
  exit 0
fi

if [[ " $(arc_state_get "$run_state" completed_steps) " != *" build "* ]]; then
  if shortage="$(arc_disk_shortage)"; then
    write_last_check "pending; not enough free disk space" "$target_version" "$live_version"
    notify_blocked disk 21600 "Arc Alive $target_version cannot build: low disk space" \
      "Refusing to start the build for Chromium $target_version: $shortage. Free some space; the next poll retries automatically."
    decision "pending: not enough free disk space ($shortage)"
    exit 0
  fi
  [[ "$dry_run" == 1 ]] || arc_clear_throttle disk
fi

if [[ "$dry_run" == 1 ]]; then
  write_last_check "would launch run" "$target_version" "$live_version"
  if [[ -n "$content_ublock" ]]; then
    decision "would launch: $ARC_AUTORELEASE_ROOT/run.sh $target_version --ublock-version $content_ublock"
  else
    decision "would launch: $ARC_AUTORELEASE_ROOT/run.sh $target_version"
  fi
  exit 0
fi

launch_run "$target_version" "$live_version" "$content_ublock"
