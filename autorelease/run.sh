#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib/common.sh
# shellcheck disable=SC1091
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

usage() {
  echo "usage: $0 [--dry-run] <chromium version>" >&2
}

dry_run=0
version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry_run=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      if [[ -n "$version" ]]; then usage; exit 2; fi
      version="$1"
      ;;
  esac
  shift
done

[[ -n "$version" ]] || { usage; exit 2; }
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || arc_die "invalid Chromium version: $version"

if [[ "$dry_run" == 1 ]]; then
  ARC_NOTIFY_DRY_RUN=1
  export ARC_NOTIFY_DRY_RUN
  echo "dry run for Chromium $version"
  echo "run dir: $ARC_STATE_DIR/runs/$version"
  echo "pre-build gates:"
  shopt -s nullglob
  pre_gates=("$ARC_AUTORELEASE_ROOT"/gates/1?-*.sh)
  post_gates=("$ARC_AUTORELEASE_ROOT"/gates/[2-4]?-*.sh)
  if ((${#pre_gates[@]})); then printf '  %s\n' "${pre_gates[@]}"; else echo "  none found"; fi
  echo "build command:"
  printf '  env ARC_CHROMIUM_SRC=%q CHROMIUM_SRC=%q DEVELOPER_DIR=%q TART_HOME=%q %q %q --official\n' \
    "$ARC_CHROMIUM_SRC" "$ARC_CHROMIUM_SRC" "$ARC_DEVELOPER_DIR" "$TART_HOME" \
    "$ARC_ENGINE_REPO/scripts/update_chromium.sh" "$version"
  echo "package command:"
  echo "  $ARC_AUTORELEASE_ROOT/package-engine.sh $ARC_STATE_DIR/runs/$version"
  echo "post-build gates:"
  if ((${#post_gates[@]})); then printf '  %s\n' "${post_gates[@]}"; else echo "  none found"; fi
  echo "publish command:"
  echo "  $ARC_AUTORELEASE_ROOT/publish.sh $ARC_STATE_DIR/runs/$version"
  echo "engine push:"
  echo "  git -C $ARC_ENGINE_REPO push origin HEAD:refs/heads/chromium-$(arc_version_milestone "$version")-stable"
  echo "no state, build, publish, notification or network write performed"
  exit 0
fi

export DEVELOPER_DIR="$ARC_DEVELOPER_DIR"

arc_ensure_state_dirs
run_dir="$ARC_STATE_DIR/runs/$version"
logs_dir="$run_dir/logs"
gates_dir="$run_dir/gates"
state_file="$run_dir/state"
run_log="$logs_dir/run.log"
lockdir="$ARC_STATE_DIR/run.lock"
mkdir -p "$logs_dir" "$gates_dir"

if ! arc_lock_acquire "$lockdir" "run.sh"; then
  echo "another autorelease run is active" >&2
  exit 0
fi

current_log="$run_log"
failure_recorded=0

step_done() {
  local steps
  steps="$(arc_state_get "$state_file" completed_steps)"
  [[ " $steps " == *" $1 "* ]]
}

mark_done() {
  local steps
  steps="$(arc_state_get "$state_file" completed_steps)"
  if [[ " $steps " != *" $1 "* ]]; then
    arc_state_set "$state_file" completed_steps "${steps:+$steps }$1"
  fi
}

unmark_step() {
  local steps keep="" step
  steps="$(arc_state_get "$state_file" completed_steps)"
  for step in $steps; do
    if [[ "$step" != "$1" ]]; then
      keep="${keep:+$keep }$step"
    fi
  done
  arc_state_set "$state_file" completed_steps "$keep"
}

log_run() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$run_log"
}

begin_step() {
  arc_state_set "$state_file" step "$1"
  arc_state_set "$state_file" status in_progress
  arc_state_set "$state_file" step_started_at "$(date +%s)"
  log_run "step $1 started"
}

record_failure() {
  local step="$1" logfile="$2" exit_code="$3" now retry_after count details notify_message publish_note
  failure_recorded=1
  now="$(date +%s)"
  retry_after=$((now + 7200))
  count="$(arc_state_get "$state_file" failure_count)"
  [[ "$count" =~ ^[0-9]+$ ]] || count=0
  count=$((count + 1))
  arc_state_set "$state_file" status failed
  arc_state_set "$state_file" failed_step "$step"
  arc_state_set "$state_file" failed_at "$now"
  arc_state_set "$state_file" retry_after "$retry_after"
  arc_state_set "$state_file" failure_count "$count"
  arc_state_set "$state_file" last_exit_code "$exit_code"
  details="$(arc_tail_log "$logfile" 16)"
  {
    printf 'step: %s\n' "$step"
    printf 'exit_code: %s\n' "$exit_code"
    printf 'failed_at: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'retry_after: %s\n' "$retry_after"
    printf '\nlast log lines:\n%s\n' "$details"
  } > "$run_dir/failure.txt"
  if step_done publish; then
    publish_note="The publish step had already completed; inspect the live manifest before manual action."
  else
    publish_note="The publish step has not completed."
  fi
  notify_message="$(printf 'Target Chromium %s failed at step %s with exit %s. The next retry is no earlier than %s. %s\n\nLast log lines:\n%s' "$version" "$step" "$exit_code" "$(date -r "$retry_after" '+%Y-%m-%d %H:%M:%S')" "$publish_note" "$details")"
  arc_notify high "Arc Alive autorelease failed at $step" "$notify_message"
  log_run "step $step failed with exit $exit_code; retry no earlier than epoch $retry_after"
}

fail_run() {
  record_failure "$1" "$2" "$3"
  exit 1
}

finish_failure_trap() {
  local rc="$?"
  if [[ "$rc" -ne 0 && "$failure_recorded" != 1 ]]; then
    record_failure "$(arc_state_get "$state_file" step)" "$current_log" "$rc" || true
  fi
  arc_lock_release "$lockdir"
}
trap finish_failure_trap EXIT

write_target_json() {
  local pending="$ARC_STATE_DIR/pending-target.json" source_file="" tmp fetched=""
  if [[ -f "$pending" ]] && [[ "$(jq -r '.version // empty' "$pending" 2>/dev/null || true)" == "$version" ]]; then
    source_file="$pending"
  elif [[ -f "$run_dir/target.json" ]]; then
    if jq -e --arg v "$version" '.version == $v and (.milestone|type == "number") and (.chromium_hash|type == "string" and length > 0) and (.time != null)' "$run_dir/target.json" >/dev/null 2>&1; then
      return 0
    fi
    return 1
  else
    fetched="$(mktemp "${TMPDIR:-/tmp}/arc-target.XXXXXX")"
    if curl -fsS --max-time 30 'https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Mac&num=1' > "$fetched" && [[ "$(jq -r '.[0].version // empty' "$fetched" 2>/dev/null || true)" == "$version" ]]; then
      jq '.[0]' "$fetched" > "$fetched.one"
      source_file="$fetched.one"
    else
      rm -f "$fetched" "$fetched.one"
      return 1
    fi
  fi
  tmp="$run_dir/target.json.tmp.$$"
  if ! jq '{version:.version, previous_version:.previous_version, milestone:.milestone, chromium_hash:(.hashes.chromium // .chromium_hash), time:.time}' "$source_file" > "$tmp"; then
    rm -f "$tmp"
    if [[ -n "$fetched" ]]; then
      rm -f "$fetched" "$fetched.one"
    fi
    return 1
  fi
  if ! jq -e --arg v "$version" '.version == $v and (.milestone|type == "number") and (.chromium_hash|type == "string" and length > 0) and (.time != null)' "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    if [[ -n "$fetched" ]]; then
      rm -f "$fetched" "$fetched.one"
    fi
    return 1
  fi
  mv "$tmp" "$run_dir/target.json"
  if [[ -n "$fetched" ]]; then
    rm -f "$fetched" "$fetched.one"
  fi
}

wipe_gates() {
  if [[ "$gates_dir" == "$ARC_STATE_DIR/runs/$version/gates" ]]; then
    rm -rf "$gates_dir"
    mkdir -p "$gates_dir"
  else
    arc_die "refusing to wipe unexpected gates dir: $gates_dir"
  fi
}

require_executable() {
  local path="$1" step="$2"
  if [[ ! -x "$path" ]]; then
    printf 'required executable missing: %s\n' "$path" >> "$run_log"
    fail_run "$step" "$run_log" 127
  fi
}

run_gate_set() {
  local step="$1" pattern="$2" logfile="$logs_dir/$1.log" gate name pass any=0 gate_status
  begin_step "$step"
  current_log="$logfile"
  printf '\n== %s run at %s ==\n' "$step" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "$logfile"
  if [[ "$step" == prebuild_gates ]]; then
    wipe_gates
  else
    rm -f "$gates_dir"/[2-4]?-*.pass
  fi
  shopt -s nullglob
  for gate in "$ARC_AUTORELEASE_ROOT"/gates/$pattern; do
    [[ -x "$gate" ]] || continue
    any=1
    name="$(basename "$gate" .sh)"
    pass="$gates_dir/$name.pass"
    {
      printf '\n== %s ==\n' "$name"
    } >> "$logfile"
    if "$gate" "$run_dir" >> "$logfile" 2>&1; then
      if [[ ! -s "$pass" ]]; then
        printf 'gate %s exited 0 but did not write %s\n' "$name" "$pass" >> "$logfile"
        fail_run "$step" "$logfile" 1
      fi
      printf 'gate %s passed\n' "$name" >> "$logfile"
    else
      gate_status=$?
      printf 'gate %s failed\n' "$name" >> "$logfile"
      fail_run "$step" "$logfile" "$gate_status"
    fi
  done
  if [[ "$any" == 0 ]]; then
    printf 'no executable gates matched autorelease/gates/%s\n' "$pattern" >> "$logfile"
    fail_run "$step" "$logfile" 1
  fi
  mark_done "$step"
  log_run "step $step passed"
}

run_update_once() {
  local logfile="$1" engine_state existing_target existing_steps existing_complete use_restart=0
  engine_state="$ARC_ENGINE_REPO/out/update/state"
  if [[ -f "$engine_state" ]]; then
    existing_target="$(sed -n 's/^target=//p' "$engine_state" | tail -1)"
    existing_steps="$(sed -n 's/^steps=//p' "$engine_state" | tail -1)"
    existing_complete="$(sed -n 's/^complete=//p' "$engine_state" | tail -1)"
    if [[ -n "$existing_target" && "$existing_target" != "$version" && -n "$existing_steps" && -z "$existing_complete" ]]; then
      use_restart=1
      printf 'discarding unfinished update state for superseded target %s\n' "$existing_target" >> "$logfile"
    fi
  fi
  if [[ "$use_restart" == 1 ]]; then
    env \
      ARC_CHROMIUM_SRC="$ARC_CHROMIUM_SRC" \
      CHROMIUM_SRC="$ARC_CHROMIUM_SRC" \
      DEVELOPER_DIR="$ARC_DEVELOPER_DIR" \
      TART_HOME="$TART_HOME" \
      "$ARC_ENGINE_REPO/scripts/update_chromium.sh" "$version" --official --restart \
      >> "$logfile" 2>&1
  else
    env \
      ARC_CHROMIUM_SRC="$ARC_CHROMIUM_SRC" \
      CHROMIUM_SRC="$ARC_CHROMIUM_SRC" \
      DEVELOPER_DIR="$ARC_DEVELOPER_DIR" \
      TART_HOME="$TART_HOME" \
      "$ARC_ENGINE_REPO/scripts/update_chromium.sh" "$version" --official \
      >> "$logfile" 2>&1
  fi
}

run_fixer_agent() {
  local attempt="$1" update_exit="$2" build_log="$3" effort logfile prompt_file failure_file prompt status
  if [[ "$attempt" == 1 ]]; then effort=medium; else effort=high; fi
  logfile="$logs_dir/fixer-$attempt.log"
  prompt_file="$logs_dir/fixer-$attempt.prompt.md"
  failure_file="$run_dir/fixer-$attempt-failure.md"
  {
    cat "$ARC_AUTORELEASE_ROOT/agent-brief.md"
    printf '\nRun context\n\n'
    printf -- '- Target Chromium version: %s\n' "$version"
    printf -- '- update_chromium.sh exit code: %s\n' "$update_exit"
    printf -- '- Fixer attempt: %s of 2\n' "$attempt"
    printf -- '- Release engine worktree: %s\n' "$ARC_ENGINE_REPO"
    printf -- '- Release Chromium checkout: %s\n' "$ARC_CHROMIUM_SRC"
    printf -- '- Build log to inspect: %s\n' "$build_log"
    printf -- '- Write the failure summary here if you cannot fix it: %s\n' "$failure_file"
    printf -- '- The pipeline will rerun update_chromium.sh after you stop. Leave the release tree ready for that rerun.\n\n'
    # shellcheck disable=SC2016
    printf 'Recent build log tail:\n\n```\n%s\n```\n' "$(arc_tail_log "$build_log" 80)"
  } > "$prompt_file"
  prompt="$(cat "$prompt_file")"
  ARC_FIXER_PROMPT="$prompt"
  ARC_FIXER_EFFORT="$effort"
  export ARC_FIXER_PROMPT ARC_FIXER_EFFORT ARC_ENGINE_REPO ARC_DEVELOPER_DIR ARC_CHROMIUM_SRC TART_HOME ARC_CLAUDE
  status=0
  # shellcheck disable=SC2016
  arc_run_with_timeout 14400 /bin/bash -c '
    cd "$ARC_ENGINE_REPO" || exit 1
    export DEVELOPER_DIR="$ARC_DEVELOPER_DIR"
    export ARC_CHROMIUM_SRC="$ARC_CHROMIUM_SRC"
    export CHROMIUM_SRC="$ARC_CHROMIUM_SRC"
    export TART_HOME="$TART_HOME"
    exec "$ARC_CLAUDE" -p --model opus --effort "$ARC_FIXER_EFFORT" --permission-mode bypassPermissions --output-format text "$ARC_FIXER_PROMPT"
  ' >> "$logfile" 2>&1 || status=$?
  if [[ "$status" == 124 ]]; then
    printf '\nfixer agent timed out after 4 hours\n' >> "$logfile"
  fi
  return "$status"
}

run_build_step() {
  local step=build logfile="$logs_dir/build.log" update_status attempts agent_status
  begin_step "$step"
  current_log="$logfile"
  require_executable "$ARC_ENGINE_REPO/scripts/update_chromium.sh" "$step"
  update_status=0
  run_update_once "$logfile" || update_status=$?
  while [[ "$update_status" == 1 || "$update_status" == 3 ]]; do
    attempts="$(arc_state_get "$state_file" fixer_attempts)"
    [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
    if (( attempts >= 2 )); then
      printf 'update_chromium.sh still fails after two fixer attempts\n' >> "$logfile"
      fail_run "$step" "$logfile" "$update_status"
    fi
    attempts=$((attempts + 1))
    arc_state_set "$state_file" fixer_attempts "$attempts"
    log_run "update_chromium.sh exited $update_status; starting fixer attempt $attempts"
    agent_status=0
    run_fixer_agent "$attempts" "$update_status" "$logfile" || agent_status=$?
    if [[ "$agent_status" != 0 ]]; then
      printf 'fixer agent attempt %s exited %s; rerunning update_chromium.sh anyway\n' "$attempts" "$agent_status" >> "$logfile"
    fi
    wipe_gates
    unmark_step prebuild_gates
    run_gate_set prebuild_gates '1?-*.sh'
    arc_state_set "$state_file" step "$step"
    arc_state_set "$state_file" status in_progress
    current_log="$logfile"
    log_run "step build resumed after the fixer and pre-build gates"
    printf '\n== update_chromium.sh rerun after fixer attempt %s ==\n' "$attempts" >> "$logfile"
    update_status=0
    run_update_once "$logfile" || update_status=$?
  done
  if [[ "$update_status" != 0 ]]; then
    printf 'update_chromium.sh exited %s\n' "$update_status" >> "$logfile"
    fail_run "$step" "$logfile" "$update_status"
  fi
  mark_done "$step"
  log_run "step build passed"
}

run_package_step() {
  local step=package logfile="$logs_dir/package.log"
  begin_step "$step"
  current_log="$logfile"
  require_executable "$ARC_AUTORELEASE_ROOT/package-engine.sh" "$step"
  if "$ARC_AUTORELEASE_ROOT/package-engine.sh" "$run_dir" >> "$logfile" 2>&1; then
    if [[ ! -s "$run_dir/build-id" ]]; then
      printf 'package-engine.sh exited 0 but did not write build-id\n' > "$logfile"
      fail_run "$step" "$logfile" 1
    fi
    mark_done "$step"
    log_run "step package passed"
  else
    fail_run "$step" "$logfile" 1
  fi
}

run_publish_step() {
  local step=publish logfile="$logs_dir/publish.log"
  begin_step "$step"
  current_log="$logfile"
  require_executable "$ARC_AUTORELEASE_ROOT/publish.sh" "$step"
  if "$ARC_AUTORELEASE_ROOT/publish.sh" "$run_dir" >> "$logfile" 2>&1; then
    mark_done "$step"
    log_run "step publish passed"
  else
    fail_run "$step" "$logfile" 1
  fi
}

choose_engine_tag() {
  if git -C "$ARC_ENGINE_REPO" tag --list 'chromium-*' 2>/dev/null | grep -q .; then
    printf 'chromium-%s\n' "$version"
  elif git -C "$ARC_ENGINE_REPO" tag --list 'v*' 2>/dev/null | grep -q .; then
    printf 'v%s\n' "$version"
  elif git -C "$ARC_ENGINE_REPO" tag --list '[0-9]*' 2>/dev/null | grep -q .; then
    printf '%s\n' "$version"
  else
    printf 'chromium-%s\n' "$version"
  fi
}

run_engine_push_step() {
  local step=engine_push logfile="$logs_dir/engine-push.log" milestone branch tag
  begin_step "$step"
  current_log="$logfile"
  printf '\n== engine push at %s ==\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "$logfile"
  milestone="$(jq -r '.milestone // empty' "$run_dir/target.json" 2>/dev/null || true)"
  [[ "$milestone" =~ ^[0-9]+$ ]] || milestone="$(arc_version_milestone "$version")"
  branch="chromium-$milestone-stable"
  tag="$(choose_engine_tag)"
  if [[ ! -d "$ARC_ENGINE_REPO" ]]; then
    printf 'engine repo missing: %s\n' "$ARC_ENGINE_REPO" >> "$logfile"
    fail_run "$step" "$logfile" 1
  fi
  if ! git -C "$ARC_ENGINE_REPO" add -A >> "$logfile" 2>&1; then
    fail_run "$step" "$logfile" 1
  fi
  if git -C "$ARC_ENGINE_REPO" diff --cached --quiet; then
    printf 'no engine worktree changes to commit\n' >> "$logfile"
  elif ! git -C "$ARC_ENGINE_REPO" commit -m "Release Chromium $version" >> "$logfile" 2>&1; then
    fail_run "$step" "$logfile" 1
  fi
  if ! git -C "$ARC_ENGINE_REPO" push origin "HEAD:refs/heads/$branch" >> "$logfile" 2>&1; then
    fail_run "$step" "$logfile" 1
  fi
  if ! git -C "$ARC_ENGINE_REPO" rev-parse -q --verify "refs/tags/$tag" >/dev/null 2>&1; then
    if ! git -C "$ARC_ENGINE_REPO" tag -a "$tag" -m "Release Chromium $version" >> "$logfile" 2>&1; then
      fail_run "$step" "$logfile" 1
    fi
  fi
  if ! git -C "$ARC_ENGINE_REPO" push origin "refs/tags/$tag:refs/tags/$tag" >> "$logfile" 2>&1; then
    fail_run "$step" "$logfile" 1
  fi
  mark_done "$step"
  log_run "step engine_push passed"
}

published_release_id() {
  local live_file payload release_id=""
  if [[ -s "$run_dir/publish-release-id" ]]; then
    cat "$run_dir/publish-release-id"
    return 0
  fi
  live_file="$(mktemp "${TMPDIR:-/tmp}/arc-live-after.XXXXXX")"
  if curl -fsS --max-time 20 'https://arc.axu.dev/update/v1/stable.json' > "$live_file" 2>/dev/null; then
    payload="$(python3 - "$live_file" <<'PY'
import base64, json, sys
try:
    outer = json.load(open(sys.argv[1], encoding='utf-8'))
    obj = json.loads(base64.b64decode(outer['payload']).decode('utf-8')) if isinstance(outer, dict) and isinstance(outer.get('payload'), str) else outer
    print((obj.get('release') or {}).get('id') or '')
except Exception:
    pass
PY
)"
    release_id="$payload"
  fi
  rm -f "$live_file"
  printf '%s\n' "$release_id"
}

if ! write_target_json; then
  fail_run target "$run_log" 1
fi
mark_done target

iteration=0
while (( iteration < 20 )); do
  iteration=$((iteration + 1))
  if ! step_done prebuild_gates; then
    run_gate_set prebuild_gates '1?-*.sh'
    continue
  fi
  if ! step_done build; then
    run_build_step
    continue
  fi
  if ! step_done package; then
    run_package_step
    continue
  fi
  if ! step_done postbuild_gates; then
    run_gate_set postbuild_gates '[2-4]?-*.sh'
    continue
  fi
  if ! step_done publish; then
    run_publish_step
    continue
  fi
  if ! step_done engine_push; then
    run_engine_push_step
    continue
  fi
  break
done

if (( iteration >= 20 )); then
  fail_run state_machine "$run_log" 1
fi

arc_state_set "$state_file" status "done"
arc_state_set "$state_file" done_at "$(date +%s)"
arc_state_set "$state_file" retry_after 0
release_id="$(published_release_id)"
if [[ -z "$release_id" ]]; then
  release_id="$version"
fi
if [[ "$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-target.json" 2>/dev/null || true)" == "$version" ]]; then
  rm -f "$ARC_STATE_DIR/pending-target.json" "$ARC_STATE_DIR/pending/target.json"
fi
arc_notify default "Arc Alive $release_id published" "Arc Alive $release_id published (Chromium $version)."
log_run "Chromium $version published as Arc Alive $release_id"
