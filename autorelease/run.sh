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
  echo "usage: $0 [--dry-run] [--ublock-version <version>] <chromium version>" >&2
}

dry_run=0
version=""
ublock_version=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry_run=1 ;;
    --ublock-version)
      shift
      [[ $# -gt 0 ]] || { usage; exit 2; }
      ublock_version="$1"
      ;;
    -h|--help) usage; exit 0 ;;
    *)
      if [[ -n "$version" ]]; then usage; exit 2; fi
      version="$1"
      ;;
  esac
  shift
done

[[ -n "$version" ]] || { usage; exit 2; }
arc_is_version "$version" || arc_die "invalid Chromium version: $version"
if [[ -n "$ublock_version" ]]; then
  arc_ublock_version_valid "$ublock_version" || arc_die "invalid uBlock Origin version: $ublock_version"
fi
run_key="$version"
if [[ -n "$ublock_version" ]]; then
  run_key="$version-ublock-$ublock_version"
fi

ARC_UPDATE_TIMEOUT="${ARC_UPDATE_TIMEOUT:-43200}"
ARC_FIXER_TIMEOUT="${ARC_FIXER_TIMEOUT:-14400}"
ARC_GATE_TIMEOUT="${ARC_GATE_TIMEOUT:-14400}"
ARC_PACKAGE_TIMEOUT="${ARC_PACKAGE_TIMEOUT:-7200}"
ARC_PUBLISH_TIMEOUT="${ARC_PUBLISH_TIMEOUT:-10800}"
ARC_RETRY_DELAY="${ARC_RETRY_DELAY:-7200}"
ARC_FIXER_MAX_TOTAL="${ARC_FIXER_MAX_TOTAL:-6}"
PRE_GATES='1?-*.sh'
POST_GATES='[2-9]?-*.sh'
milestone="$(arc_version_milestone "$version")"
engine_branch="chromium-$milestone-stable"

if [[ "$dry_run" == 1 ]]; then
  ARC_NOTIFY_DRY_RUN=1
  export ARC_NOTIFY_DRY_RUN
  echo "dry run for Chromium $version"
  echo "run dir: $ARC_STATE_DIR/runs/$run_key"
  shopt -s nullglob
  # shellcheck disable=SC2206
  pre_gates=("$ARC_AUTORELEASE_ROOT"/gates/$PRE_GATES)
  # shellcheck disable=SC2206
  post_gates=("$ARC_AUTORELEASE_ROOT"/gates/$POST_GATES)
  echo "engine sync: fast-forward or rebase $ARC_ENGINE_REPO onto origin/$engine_branch while its tree is clean"
  echo "pre-build gates:"
  if ((${#pre_gates[@]})); then printf '  %s\n' "${pre_gates[@]}"; else echo "  none found"; fi
  echo "build command (refused below ${ARC_MIN_T9_FREE_GB} GB free on $ARC_T9 or ${ARC_MIN_ROOT_FREE_GB} GB on /):"
  printf '  env ARC_CHROMIUM_SRC=%q CHROMIUM_SRC=%q DEVELOPER_DIR=%q TART_HOME=%q %q %q --official\n' \
    "$ARC_CHROMIUM_SRC" "$ARC_CHROMIUM_SRC" "$ARC_DEVELOPER_DIR" "$TART_HOME" \
    "$ARC_ENGINE_REPO/scripts/update_chromium.sh" "$version"
  echo "fixer on update_chromium.sh exit 1, 3 or 4: $ARC_CLAUDE -p --model $ARC_CLAUDE_MODEL --effort medium|high --permission-mode bypassPermissions"
  echo "engine commit: git -c commit.gpgsign=false -C $ARC_ENGINE_REPO commit -m 'Target Chromium $version' (pipeline commits are unsigned), then the pre-build gates run again"
  echo "package command:"
  echo "  $ARC_AUTORELEASE_ROOT/package-engine.sh $ARC_STATE_DIR/runs/$version"
  echo "post-build gates:"
  if ((${#post_gates[@]})); then printf '  %s\n' "${post_gates[@]}"; else echo "  none found"; fi
  echo "publish command:"
  echo "  $ARC_AUTORELEASE_ROOT/publish.sh $ARC_STATE_DIR/runs/$version"
  echo "engine push:"
  echo "  git -C $ARC_ENGINE_REPO push origin HEAD:refs/heads/$engine_branch (rebased onto origin first if it moved, never forced)"
  echo "no state, build, publish, notification or network write performed"
  exit 0
fi

export DEVELOPER_DIR="$ARC_DEVELOPER_DIR"
arc_disable_commit_signing
if [[ -z "${TMPDIR:-}" ]]; then
  TMPDIR="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo /tmp)"
fi
export TMPDIR

arc_ensure_state_dirs
run_dir="$ARC_STATE_DIR/runs/$run_key"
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
ps -o pgid= -p $$ | tr -d ' ' > "$lockdir/pgid"
printf '%s\n' "$run_key" > "$lockdir/version"
/usr/bin/caffeinate -i -w $$ >/dev/null 2>&1 &

current_log="$run_log"
failure_recorded=0
fixer_runs_this_invocation=0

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
  current_log="$run_log"
  log_run "step $1 started"
}

t9_present() {
  [[ -d "$ARC_T9" && -d "$ARC_ENGINE_REPO" && -d "$ARC_CHROMIUM_SRC" ]]
}

record_failure() {
  local step="$1" logfile="$2" exit_code="$3" delay="${4:-$ARC_RETRY_DELAY}" level="${5:-high}" custom_title="${6:-}"
  local now retry_after count details notify_message publish_note title
  failure_recorded=1
  now="$(date +%s)"
  title="Arc Alive autorelease failed at $step"
  if [[ -n "$custom_title" ]]; then
    title="$custom_title"
  fi
  if ! t9_present; then
    delay=0
    level=default
    title="Arc Alive autorelease paused: T9 SSD is gone"
  fi
  retry_after=$((now + delay))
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
  if ! t9_present; then
    publish_note="$publish_note The run resumes once the T9 SSD is mounted on Side B again."
  fi
  notify_message="$(printf 'Target Chromium %s failed at step %s with exit %s (failure %s). The next retry is no earlier than %s. %s\n\nLast log lines:\n%s' \
    "$version" "$step" "$exit_code" "$count" "$(date -r "$retry_after" '+%Y-%m-%d %H:%M:%S')" "$publish_note" "$details")"
  arc_notify "$level" "$title" "$notify_message" || true
  log_run "step $step failed with exit $exit_code; retry no earlier than epoch $retry_after"
}

fail_run() {
  record_failure "$@"
  exit 1
}

interrupted=0
finish_trap() {
  local rc="$?" child
  if [[ "$interrupted" == 1 ]]; then
    for child in $(pgrep -P $$ 2>/dev/null || true); do
      arc_kill_tree "$child"
    done
    if [[ "$failure_recorded" != 1 ]]; then
      record_failure "$(arc_state_get "$state_file" step)" "$current_log" "$rc" 0 default || true
    fi
  elif [[ "$rc" -ne 0 && "$failure_recorded" != 1 ]]; then
    record_failure "$(arc_state_get "$state_file" step)" "$current_log" "$rc" || true
  fi
  arc_lock_release "$lockdir"
}
trap finish_trap EXIT
trap 'interrupted=1; exit 143' TERM
trap 'interrupted=1; exit 130' INT
trap 'interrupted=1; exit 129' HUP

arc_state_set "$state_file" started_at "$(date +%s)"
log_run "run for Chromium $version started (pid $$)"

valid_target_json() {
  jq -e --arg v "$version" --arg uv "$ublock_version" \
    '.version == $v and (.milestone|type == "number") and (.chromium_hash|type == "string" and length > 0) and (.time != null) and (($uv == "") or (.update_kind == "ublock" and .ublock_version == $uv))' \
    "$1" >/dev/null 2>&1
}

write_target_json() {
  local pending="$ARC_STATE_DIR/pending-target.json" source_file="" tmp fetched=""
  if [[ -f "$pending" ]] && [[ "$(jq -r '.version // empty' "$pending" 2>/dev/null || true)" == "$version" ]]; then
    source_file="$pending"
  elif [[ -f "$run_dir/target.json" ]]; then
    valid_target_json "$run_dir/target.json"
    return
  else
    fetched="$(mktemp "${TMPDIR:-/tmp}/arc-target.XXXXXX")"
    if arc_run_with_timeout 60 curl -fsS --max-time 30 "$ARC_CHROME_RELEASES_URL" > "$fetched" &&
      [[ "$(jq -r '.[0].version // empty' "$fetched" 2>/dev/null || true)" == "$version" ]]; then
      jq '.[0]' "$fetched" > "$fetched.one"
      source_file="$fetched.one"
    else
      rm -f "$fetched" "$fetched.one"
      return 1
    fi
  fi
  tmp="$run_dir/target.json.tmp.$$"
  if jq --arg uv "$ublock_version" \
    '{version:.version, previous_version:.previous_version, milestone:.milestone, chromium_hash:(.hashes.chromium // .chromium_hash), time:.time} + (if $uv == "" then {} else {update_kind:"ublock", ublock_version:$uv} end)' \
    "$source_file" > "$tmp" && valid_target_json "$tmp"; then
    mv "$tmp" "$run_dir/target.json"
  else
    rm -f "$tmp"
    [[ -z "$fetched" ]] || rm -f "$fetched" "$fetched.one"
    return 1
  fi
  [[ -z "$fetched" ]] || rm -f "$fetched" "$fetched.one"
}

engine_git() {
  git -c commit.gpgsign=false -C "$ARC_ENGINE_REPO" "$@"
}

engine_tracked_changes() {
  [[ -n "$(engine_git status --porcelain --untracked-files=no)" ]]
}

engine_update_state() {
  local key="$1" file="$ARC_ENGINE_REPO/out/update/state"
  [[ -f "$file" ]] || return 0
  sed -n "s/^$key=//p" "$file" | tail -1
}

engine_update_unfinished() {
  [[ -n "$(engine_update_state steps)" && -z "$(engine_update_state complete)" ]]
}

check_engine_origin() {
  local url
  url="$(engine_git remote get-url origin 2>/dev/null || true)"
  case "$url" in
    *"github.com/$ARC_ENGINE_GH_REPO"|*"github.com/$ARC_ENGINE_GH_REPO.git"|*"github.com:$ARC_ENGINE_GH_REPO"|*"github.com:$ARC_ENGINE_GH_REPO.git") return 0 ;;
  esac
  [[ -n "${ARC_ENGINE_ORIGIN_OVERRIDE:-}" && "$url" == "$ARC_ENGINE_ORIGIN_OVERRIDE" ]]
}

fetch_engine_branch() {
  arc_run_with_timeout 300 git -C "$ARC_ENGINE_REPO" fetch origin \
    "+refs/heads/$engine_branch:refs/remotes/origin/$engine_branch"
}

rebase_engine_onto_origin() {
  local logfile="$1" step="$2"
  if engine_git merge-base --is-ancestor "origin/$engine_branch" HEAD; then
    return 0
  fi
  if engine_git merge-base --is-ancestor HEAD "origin/$engine_branch"; then
    printf 'fast-forwarding the release engine to origin/%s\n' "$engine_branch" >> "$logfile"
    engine_git merge --ff-only "origin/$engine_branch" >> "$logfile" 2>&1 || fail_run "$step" "$logfile" 1
    return 0
  fi
  printf 'origin/%s moved; rebasing the release engine commits onto it\n' "$engine_branch" >> "$logfile"
  if ! engine_git rebase "origin/$engine_branch" >> "$logfile" 2>&1; then
    engine_git rebase --abort >> "$logfile" 2>&1 || true
    printf 'rebase onto origin/%s conflicted; the release worktree is left at its previous commit\n' "$engine_branch" >> "$logfile"
    fail_run "$step" "$logfile" 1
  fi
}

guard_trees() {
  local problem
  if ! problem="$(arc_check_owned_trees)"; then
    printf 'refusing to run: %s\n' "$problem" >> "$run_log"
    fail_run guard "$run_log" 1 "$ARC_RETRY_DELAY" urgent
  fi
  if ! check_engine_origin; then
    printf 'refusing to run: origin of %s is not github.com/%s\n' "$ARC_ENGINE_REPO" "$ARC_ENGINE_GH_REPO" >> "$run_log"
    fail_run guard "$run_log" 1 "$ARC_RETRY_DELAY" urgent
  fi
}

sync_engine_tree() {
  local logfile="$logs_dir/engine-sync.log"
  step_done build && return 0
  begin_step engine_sync
  current_log="$logfile"
  printf '\n== engine sync at %s ==\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "$logfile"
  if ! fetch_engine_branch >> "$logfile" 2>&1; then
    printf 'warning: could not fetch origin/%s; building from the local branch\n' "$engine_branch" >> "$logfile"
    return 0
  fi
  if engine_tracked_changes || engine_update_unfinished; then
    printf 'release worktree has an update in progress; leaving it for the resumed build\n' >> "$logfile"
    return 0
  fi
  rebase_engine_onto_origin "$logfile" engine_sync
}

refresh_dist_refs() {
  local logfile="$1"
  if ! arc_run_with_timeout 300 git -C "$ARC_DIST_REPO" fetch --quiet origin >> "$logfile" 2>&1; then
    printf 'warning: git fetch in %s failed; gates that read the published state may fail\n' "$ARC_DIST_REPO" >> "$logfile"
  fi
}

wipe_gates() {
  if [[ "$gates_dir" == "$ARC_STATE_DIR/runs/$run_key/gates" ]]; then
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

check_required_gates() {
  local step="$1" pattern="$2" logfile="$3" line name
  if [[ ! -f "$ARC_AUTORELEASE_ROOT/gates/REQUIRED" ]]; then
    printf 'gate list %s is missing\n' "$ARC_AUTORELEASE_ROOT/gates/REQUIRED" >> "$logfile"
    fail_run "$step" "$logfile" 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    name="$(printf '%s' "$line" | tr -d '[:space:]')"
    [[ -n "$name" ]] || continue
    name="$(basename "$name")"
    name="${name%.sh}"
    name="${name%.pass}"
    # shellcheck disable=SC2053
    [[ "$name.sh" == $pattern ]] || continue
    if [[ ! -x "$ARC_AUTORELEASE_ROOT/gates/$name.sh" ]]; then
      printf 'required gate %s is missing or not executable\n' "$name" >> "$logfile"
      fail_run "$step" "$logfile" 1
    fi
  done < "$ARC_AUTORELEASE_ROOT/gates/REQUIRED"
}

run_gate_set() {
  local step="$1" pattern="$2" logfile="$logs_dir/$1.log" gate name pass any=0 gate_status
  begin_step "$step"
  current_log="$logfile"
  printf '\n== %s run at %s ==\n' "$step" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "$logfile"
  check_required_gates "$step" "$pattern" "$logfile"
  if [[ "$step" == prebuild_gates ]]; then
    wipe_gates
  else
    rm -f "$gates_dir"/[2-9]?-*.pass
  fi
  refresh_dist_refs "$logfile"
  shopt -s nullglob
  for gate in "$ARC_AUTORELEASE_ROOT"/gates/$pattern; do
    name="$(basename "$gate" .sh)"
    if [[ ! -x "$gate" ]]; then
      printf 'gate %s is not executable\n' "$name" >> "$logfile"
      fail_run "$step" "$logfile" 126
    fi
    any=1
    pass="$gates_dir/$name.pass"
    printf '\n== %s ==\n' "$name" >> "$logfile"
    gate_status=0
    arc_run_with_timeout "$ARC_GATE_TIMEOUT" "$gate" "$run_dir" >> "$logfile" 2>&1 || gate_status=$?
    if [[ "$gate_status" != 0 ]]; then
      printf 'gate %s failed with exit %s\n' "$name" "$gate_status" >> "$logfile"
      fail_run "$step" "$logfile" "$gate_status"
    fi
    if [[ ! -s "$pass" ]]; then
      printf 'gate %s exited 0 but did not write %s\n' "$name" "$pass" >> "$logfile"
      fail_run "$step" "$logfile" 1
    fi
    printf 'gate %s passed\n' "$name" >> "$logfile"
  done
  shopt -u nullglob
  if [[ "$any" == 0 ]]; then
    printf 'no executable gates matched autorelease/gates/%s\n' "$pattern" >> "$logfile"
    fail_run "$step" "$logfile" 1
  fi
  mark_done "$step"
  log_run "step $step passed"
}

ublock_pending_version() {
  local candidate=""
  if [[ -n "$ublock_version" ]]; then
    printf '%s\n' "$ublock_version"
    return 0
  fi
  if [[ -f "$ARC_STATE_DIR/pending-ublock.json" ]]; then
    candidate="$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-ublock.json" 2>/dev/null || true)"
    if arc_ublock_version_valid "$candidate"; then
      printf '%s\n' "$candidate"
    fi
  fi
}

ublock_expected_digest() {
  local pending="$ARC_STATE_DIR/pending-ublock.json" digest
  [[ "$(jq -r '.version // empty' "$pending" 2>/dev/null || true)" == "$1" ]] || return 1
  digest="$(jq -r '.digest // empty' "$pending" 2>/dev/null || true)"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$digest"
}

ublock_tree_blocked() {
  if engine_update_unfinished && [[ "$(engine_update_state target)" != "$version" ]]; then
    return 0
  fi
  engine_git status --porcelain --untracked-files=no | grep -qv '^.. bundled-extensions/ublock-origin.json$'
}

finish_ublock_covered() {
  local current="$1" desired="$2" pending_ubo
  pending_ubo="$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-ublock.json" 2>/dev/null || true)"
  if arc_ublock_version_valid "$pending_ubo" && [[ "$(arc_ublock_version_cmp "$current" "$pending_ubo")" != -1 ]]; then
    rm -f "$ARC_STATE_DIR/pending-ublock.json"
  fi
  arc_state_set "$state_file" status superseded
  arc_state_set "$state_file" done_at "$(date +%s)"
  arc_state_set "$state_file" retry_after 0
  arc_state_set "$state_file" superseded_by "ublock-$current"
  log_run "the release tree already bundles uBlock Origin $current (requested $desired); stopping the content run without publishing"
  arc_notify default "Arc Alive skipped the uBlock Origin $desired content release" \
    "The release engine in $ARC_ENGINE_REPO already pins uBlock Origin $current, so the same-Chromium content run for $version stopped before building. It ships with the next Chromium release if it is not live yet." || true
  exit 0
}

restore_ublock_pin() {
  local backup="$1"
  [[ -f "$backup" ]] || return 0
  cp "$backup" "$ARC_ENGINE_REPO/bundled-extensions/ublock-origin.json"
}

run_ublock_update_step() {
  local step=ublock_update logfile="$logs_dir/ublock-update.log" desired current cmp pin backup zip sha expected verify status=0 required=0
  begin_step "$step"
  current_log="$logfile"
  printf '\n== uBlock Origin update check at %s ==\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "$logfile"
  if step_done build; then
    printf 'the build step already ran; leaving any pending uBlock Origin update for the next run\n' >> "$logfile"
    mark_done "$step"
    return 0
  fi
  desired="$(ublock_pending_version)"
  if [[ -z "$desired" ]]; then
    printf 'no pending uBlock Origin update\n' >> "$logfile"
    mark_done "$step"
    return 0
  fi
  [[ -n "$ublock_version" ]] && required=1
  if ublock_tree_blocked; then
    printf 'the release tree already has an update or uncommitted tracked changes; leaving uBlock Origin %s for a later run\n' "$desired" >> "$logfile"
    if [[ "$required" == 1 ]]; then
      fail_run "$step" "$logfile" 1
    fi
    mark_done "$step"
    return 0
  fi
  pin="$ARC_ENGINE_REPO/bundled-extensions/ublock-origin.json"
  if [[ ! -f "$pin" ]]; then
    printf 'bundled uBlock Origin pin is missing: %s\n' "$pin" >> "$logfile"
    [[ "$required" == 1 ]] && fail_run "$step" "$logfile" 1
    mark_done "$step"
    return 0
  fi
  current="$(jq -r '.version // empty' "$pin" 2>/dev/null || true)"
  if ! arc_ublock_version_valid "$current"; then
    printf 'bundled uBlock Origin pin has invalid version %s\n' "${current:-empty}" >> "$logfile"
    [[ "$required" == 1 ]] && fail_run "$step" "$logfile" 1
    mark_done "$step"
    return 0
  fi
  cmp="$(arc_ublock_version_cmp "$desired" "$current")"
  if (( cmp <= 0 )); then
    printf 'bundled uBlock Origin %s already covers requested %s\n' "$current" "$desired" >> "$logfile"
    [[ "$required" == 1 ]] && finish_ublock_covered "$current" "$desired"
    jq -n --arg from "$current" --arg to "$current" --arg sha "$(jq -r '.sha256 // empty' "$pin" 2>/dev/null)" \
      '{from:$from,to:$to,sha256:$sha,already_current:true}' > "$run_dir/ublock-update.json"
    mark_done "$step"
    return 0
  fi

  if ! expected="$(ublock_expected_digest "$desired")"; then
    printf 'no GitHub SHA-256 digest is recorded for uBlock Origin %s in %s\n' "$desired" "$ARC_STATE_DIR/pending-ublock.json" >> "$logfile"
    [[ "$required" == 1 ]] && fail_run "$step" "$logfile" 1
    mark_done "$step"
    return 0
  fi
  backup="$run_dir/ublock-origin.before.json"
  cp "$pin" "$backup"
  printf 'updating bundled uBlock Origin %s -> %s\n' "$current" "$desired" >> "$logfile"
  status=0
  (cd "$ARC_ENGINE_REPO" && python3 scripts/fetch_bundled_extensions.py --pin "$desired") >> "$logfile" 2>&1 || status=$?
  if [[ "$status" == 0 ]]; then
    zip="$ARC_ENGINE_REPO/out/bundled-extensions/$(jq -r '.file // empty' "$pin" 2>/dev/null)"
    sha="$(jq -r '.sha256 // empty' "$pin" 2>/dev/null || true)"
    if [[ "$(jq -r '.version // empty' "$pin" 2>/dev/null)" != "$desired" ]]; then
      printf 'pin version did not become %s\n' "$desired" >> "$logfile"
      status=1
    elif [[ "$sha" != "$expected" ]]; then
      printf 'pinned SHA-256 %s differs from the digest GitHub published when the update was detected, %s\n' "${sha:-empty}" "$expected" >> "$logfile"
      status=1
    elif [[ ! -f "$zip" ]]; then
      printf 'downloaded Chromium zip is missing: %s\n' "$zip" >> "$logfile"
      status=1
    else
      verify="$(arc_ublock_verify_download "$zip" "$desired" "$(jq -r '.root // empty' "$pin")" "$sha" 2>>"$logfile")" || status=$?
      [[ "$status" == 0 ]] && printf 'verified download: %s\n' "$verify" >> "$logfile"
    fi
  fi
  if [[ "$status" != 0 ]]; then
    restore_ublock_pin "$backup"
    printf 'uBlock Origin update failed with status %s; the pin was restored\n' "$status" >> "$logfile"
    if [[ "$required" == 1 ]]; then
      fail_run "$step" "$logfile" "$status"
    fi
    mark_done "$step"
    return 0
  fi

  jq -n --arg from "$current" --arg to "$desired" --arg sha "$sha" \
    --arg file "$(jq -r '.file // empty' "$pin")" --arg url "$(jq -r '.url // empty' "$pin")" \
    '{from:$from,to:$to,sha256:$sha,file:$file,url:$url,already_current:false}' > "$run_dir/ublock-update.json"
  mark_done "$step"
  log_run "step ublock_update passed: $current -> $desired"
}

run_prebuild_gates() {
  if ! step_done build && engine_update_unfinished; then
    log_run "release trees hold an unfinished update to $(engine_update_state target); the pre-build gates run after the build instead"
    arc_state_set "$state_file" prebuild_deferred 1
    mark_done prebuild_gates
    return 0
  fi
  run_gate_set prebuild_gates "$PRE_GATES"
}

clear_stale_build_lock() {
  local logfile="$1" lock="${TMPDIR%/}/arc-alive-build.lock"
  [[ -d "$lock" ]] || return 0
  if pgrep -f 'update_chromium\.sh|scripts/build\.sh|scripts/package\.sh|run_vm_tests|(^|/)(autoninja|ninja|siso)( |$)' >/dev/null 2>&1; then
    printf 'build lock %s is held by a running build; update_chromium.sh waits for it\n' "$lock" >> "$logfile"
    return 0
  fi
  if rmdir "$lock" 2>/dev/null; then
    printf 'removed stale build lock %s left by an interrupted build\n' "$lock" >> "$logfile"
  fi
}

run_update_once() {
  local logfile="$1" existing_target restart=()
  existing_target="$(engine_update_state target)"
  if [[ -n "$existing_target" && "$existing_target" != "$version" ]] && engine_update_unfinished; then
    restart=(--restart)
    printf 'discarding unfinished update state for superseded target %s\n' "$existing_target" >> "$logfile"
  fi
  clear_stale_build_lock "$logfile"
  local force=() update_complete
  update_complete="$(engine_update_state complete)"
  if [[ -n "$ublock_version" && ( ! -f "$ARC_ENGINE_REPO/out/update/state" || -n "$update_complete" ) ]]; then
    force=(--force)
  fi
  arc_run_with_timeout "$ARC_UPDATE_TIMEOUT" env \
    ARC_CHROMIUM_SRC="$ARC_CHROMIUM_SRC" \
    CHROMIUM_SRC="$ARC_CHROMIUM_SRC" \
    DEVELOPER_DIR="$ARC_DEVELOPER_DIR" \
    TART_HOME="$TART_HOME" \
    "$ARC_ENGINE_REPO/scripts/update_chromium.sh" "$version" --official ${force[@]+"${force[@]}"} ${restart[@]+"${restart[@]}"} \
    >> "$logfile" 2>&1
}

run_fixer_agent() {
  local attempt="$1" effort="$2" update_exit="$3" build_log="$4" logfile prompt_file failure_file status
  logfile="$logs_dir/fixer-$attempt.log"
  prompt_file="$logs_dir/fixer-$attempt.prompt.md"
  failure_file="$run_dir/fixer-$attempt-failure.md"
  # shellcheck disable=SC2016
  {
    cat "$ARC_AUTORELEASE_ROOT/agent-brief.md"
    printf '\n## Run context\n\n'
    printf -- '- Target Chromium version: %s\n' "$version"
    printf -- '- update_chromium.sh exit code: %s (1 = error such as a build break, 3 = patch conflict, 4 = framework check or test failure)\n' "$update_exit"
    printf -- '- Fixer attempt: %s (effort %s)\n' "$attempt" "$effort"
    printf -- '- Release engine worktree: %s (branch pushes to %s)\n' "$ARC_ENGINE_REPO" "$engine_branch"
    printf -- '- Release Chromium checkout: %s\n' "$ARC_CHROMIUM_SRC"
    printf -- '- Xcode: DEVELOPER_DIR=%s\n' "$ARC_DEVELOPER_DIR"
    printf -- '- Build log to inspect: %s\n' "$build_log"
    printf -- '- Engine update state: %s/out/update/state\n' "$ARC_ENGINE_REPO"
    printf -- '- Write the failure summary here if you cannot fix it: %s\n' "$failure_file"
    printf -- '- The pipeline reruns `scripts/update_chromium.sh %s --official` after you stop. Leave the release tree ready for that rerun.\n\n' "$version"
    if [[ -f "$ARC_ENGINE_REPO/out/update/state" ]]; then
      printf 'Engine update state:\n\n```\n%s\n```\n\n' "$(cat "$ARC_ENGINE_REPO/out/update/state")"
    fi
    printf 'Recent build log tail:\n\n```\n%s\n```\n' "$(arc_tail_log "$build_log" 80)"
  } > "$prompt_file"
  status=0
  (
    cd "$ARC_ENGINE_REPO"
    export ARC_CHROMIUM_SRC CHROMIUM_SRC="$ARC_CHROMIUM_SRC" DEVELOPER_DIR="$ARC_DEVELOPER_DIR" TART_HOME
    arc_agent_run "$ARC_FIXER_TIMEOUT" "$effort" "$prompt_file" \
      "Arc Alive fixer: Chromium $version attempt $attempt ($(date -u '+%Y-%m-%d %H:%M:%SZ'))" "$ARC_ENGINE_REPO"
  ) >> "$logfile" 2>&1 || status=$?
  if [[ "$status" == 124 || "$status" == 125 ]]; then
    printf '\nfixer agent timed out after %s seconds\n' "$ARC_FIXER_TIMEOUT" >> "$logfile"
  fi
  return "$status"
}

settle_fixer_threads() {
  local logfile="$1" busy
  if busy="$(arc_t3_wait_fixers_idle "$ARC_ENGINE_REPO" "$ARC_T3_IDLE_GRACE")"; then
    return 0
  fi
  printf 'T3 fixer thread(s) %s are still running in %s after waiting %s seconds; update_chromium.sh does not run while a fixer may edit the release tree. Stop them in T3 Code on Side B.\n' \
    "$busy" "$ARC_ENGINE_REPO" "$ARC_T3_IDLE_GRACE" >> "$logfile"
  fail_run build "$logfile" 125 "$ARC_RETRY_DELAY" high "Arc Alive fixer thread still running in T3"
}

run_build_step() {
  local step=build logfile="$logs_dir/build.log" update_status total effort agent_status shortage
  begin_step "$step"
  current_log="$logfile"
  printf '\n== build at %s ==\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" >> "$logfile"
  settle_fixer_threads "$logfile"
  if shortage="$(arc_disk_shortage)"; then
    printf 'refusing to start the build: %s\n' "$shortage" >> "$logfile"
    fail_run "$step" "$logfile" 28 1800
  fi
  require_executable "$ARC_ENGINE_REPO/scripts/update_chromium.sh" "$step"
  update_status=0
  run_update_once "$logfile" || update_status=$?
  if [[ "$update_status" == 1 ]] && t9_present; then
    printf '\n== update_chromium.sh exited 1; retrying once before starting the fixer ==\n' >> "$logfile"
    update_status=0
    run_update_once "$logfile" || update_status=$?
  fi
  while [[ "$update_status" == 1 || "$update_status" == 3 || "$update_status" == 4 ]]; do
    t9_present || fail_run "$step" "$logfile" "$update_status"
    total="$(arc_state_get "$state_file" fixer_attempts)"
    [[ "$total" =~ ^[0-9]+$ ]] || total=0
    if (( total >= ARC_FIXER_MAX_TOTAL )); then
      printf 'update_chromium.sh still fails and the fixer budget of %s attempts for this target is used up; a human must fix the release tree\n' "$ARC_FIXER_MAX_TOTAL" >> "$logfile"
      fail_run "$step" "$logfile" "$update_status" "$ARC_RETRY_DELAY" urgent
    fi
    if (( fixer_runs_this_invocation >= 2 )); then
      printf 'update_chromium.sh still fails after two fixer attempts in this run\n' >> "$logfile"
      fail_run "$step" "$logfile" "$update_status"
    fi
    if (( fixer_runs_this_invocation == 0 )); then effort=medium; else effort=high; fi
    fixer_runs_this_invocation=$((fixer_runs_this_invocation + 1))
    total=$((total + 1))
    arc_state_set "$state_file" fixer_attempts "$total"
    arc_state_set "$state_file" fixer_used 1
    log_run "update_chromium.sh exited $update_status; starting fixer attempt $total (effort $effort)"
    agent_status=0
    run_fixer_agent "$total" "$effort" "$update_status" "$logfile" || agent_status=$?
    if [[ "$agent_status" == 125 ]]; then
      printf 'fixer agent attempt %s timed out and its T3 thread was still running %s seconds later; update_chromium.sh does not rerun while it may edit the release tree. Stop the thread in T3 Code on Side B.\n' \
        "$total" "$ARC_T3_IDLE_GRACE" >> "$logfile"
      fail_run "$step" "$logfile" 125 "$ARC_RETRY_DELAY" high "Arc Alive fixer thread still running in T3"
    fi
    if [[ "$agent_status" != 0 ]]; then
      printf 'fixer agent attempt %s exited %s; rerunning update_chromium.sh anyway\n' "$total" "$agent_status" >> "$logfile"
    fi
    wipe_gates
    current_log="$logfile"
    printf '\n== update_chromium.sh rerun after fixer attempt %s ==\n' "$total" >> "$logfile"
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

run_engine_commit_step() {
  local step=engine_commit logfile="$logs_dir/engine-commit.log"
  begin_step "$step"
  current_log="$logfile"
  printf '\n== engine commit at %s ==\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "$logfile"
  engine_git add -u >> "$logfile" 2>&1 || fail_run "$step" "$logfile" 1
  local commit_message="Target Chromium $version" ubo_from ubo_to
  if [[ -f "$run_dir/ublock-update.json" ]]; then
    ubo_from="$(jq -r '.from // empty' "$run_dir/ublock-update.json")"
    ubo_to="$(jq -r '.to // empty' "$run_dir/ublock-update.json")"
    if [[ -n "$ubo_from" && -n "$ubo_to" && "$ubo_from" != "$ubo_to" ]]; then
      if [[ -n "$ublock_version" ]]; then
        commit_message="Update bundled uBlock Origin to $ubo_to"
      else
        commit_message="Target Chromium $version; update bundled uBlock Origin to $ubo_to"
      fi
    fi
  fi
  if engine_git diff --cached --quiet; then
    printf 'no tracked engine changes to commit\n' >> "$logfile"
  elif ! engine_git commit -m "$commit_message" >> "$logfile" 2>&1; then
    fail_run "$step" "$logfile" 1
  fi
  wipe_gates
  unmark_step prebuild_gates
  arc_state_unset "$state_file" prebuild_deferred
  mark_done "$step"
  log_run "step engine_commit passed; the pre-build gates run again against the committed tree"
}

run_package_step() {
  local step=package logfile="$logs_dir/package.log" status=0
  begin_step "$step"
  current_log="$logfile"
  require_executable "$ARC_AUTORELEASE_ROOT/package-engine.sh" "$step"
  arc_run_with_timeout "$ARC_PACKAGE_TIMEOUT" "$ARC_AUTORELEASE_ROOT/package-engine.sh" "$run_dir" >> "$logfile" 2>&1 || status=$?
  if [[ "$status" != 0 ]]; then
    fail_run "$step" "$logfile" "$status"
  fi
  if [[ ! -s "$run_dir/build-id" ]]; then
    printf 'package-engine.sh exited 0 but did not write build-id\n' >> "$logfile"
    fail_run "$step" "$logfile" 1
  fi
  mark_done "$step"
  log_run "step package passed"
}

publish_started() {
  [[ -f "$run_dir/publish-state" ]] && grep -Eq '^(docs-writing|docs-written|committed|pushed)' "$run_dir/publish-state"
}

finish_superseded() {
  local live="$1"
  arc_state_set "$state_file" status superseded
  arc_state_set "$state_file" done_at "$(date +%s)"
  arc_state_set "$state_file" retry_after 0
  arc_state_set "$state_file" superseded_by "$live"
  if [[ "$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-target.json" 2>/dev/null || true)" == "$version" ]]; then
    rm -f "$ARC_STATE_DIR/pending-target.json" "$ARC_STATE_DIR/pending/target.json"
  fi
  log_run "live stable engine is already Chromium $live; stopping the run for $version without publishing"
  arc_notify default "Arc Alive autorelease skipped Chromium $version" \
    "The live stable engine is already Chromium $live (published from another checkout), so Side B stopped its run for $version before publishing. Local engine commits stay in $ARC_ENGINE_REPO." || true
  exit 0
}

check_superseded() {
  local live_file info live cmp
  publish_started && return 0
  live_file="$(mktemp "${TMPDIR:-/tmp}/arc-live-run.XXXXXX")"
  if ! arc_run_with_timeout 60 curl -fsS --max-time 30 "$ARC_LIVE_MANIFEST_URL" > "$live_file" 2>/dev/null ||
    ! info="$(arc_live_engine_info "$live_file" 2>/dev/null)"; then
    rm -f "$live_file"
    return 0
  fi
  rm -f "$live_file"
  live="$(printf '%s' "$info" | cut -f1)"
  cmp="$(arc_version_cmp "$live" "$version" 2>/dev/null || echo error)"
  if [[ "$cmp" == 1 ]]; then
    finish_superseded "$live"
  elif [[ "$cmp" == 0 && -z "$ublock_version" ]]; then
    finish_superseded "$live"
  fi
}

run_publish_step() {
  local step=publish logfile="$logs_dir/publish.log" status=0 repackages
  begin_step "$step"
  current_log="$logfile"
  require_executable "$ARC_AUTORELEASE_ROOT/publish.sh" "$step"
  arc_run_with_timeout "$ARC_PUBLISH_TIMEOUT" "$ARC_AUTORELEASE_ROOT/publish.sh" "$run_dir" >> "$logfile" 2>&1 || status=$?
  if [[ "$status" == 2 ]]; then
    printf 'publish.sh refused: the gate evidence does not cover this build\n' >> "$logfile"
    unmark_step prebuild_gates
    unmark_step postbuild_gates
    fail_run "$step" "$logfile" "$status" "$ARC_RETRY_DELAY" urgent
  elif [[ "$status" == 5 ]]; then
    repackages="$(arc_state_get "$state_file" repackage_count)"
    [[ "$repackages" =~ ^[0-9]+$ ]] || repackages=0
    if (( repackages >= 2 )); then
      printf 'publish.sh still reports a burned engine serial after two repackages\n' >> "$logfile"
      fail_run "$step" "$logfile" "$status" "$ARC_RETRY_DELAY" high
    fi
    repackages=$((repackages + 1))
    arc_state_set "$state_file" repackage_count "$repackages"
    printf 'publish.sh reports a burned engine serial; discarding the package and repackaging (%s of 2)\n' "$repackages" >> "$logfile"
    python3 - "$run_dir" <<'PY'
import os, shutil, sys
run_dir = sys.argv[1]
for name in ("release.json", "build-id", "engine-asset.zip", "engine.json", "publish-state", "publish-result.json", "publish-release-id"):
    try:
        os.unlink(os.path.join(run_dir, name))
    except FileNotFoundError:
        pass
shutil.rmtree(os.path.join(run_dir, "assets"), ignore_errors=True)
PY
    unmark_step package
    unmark_step postbuild_gates
    return 0
  elif [[ "$status" == 6 ]]; then
    printf 'publish.sh refused: autonomous publishing is paused by an active rollback directive\n' >> "$logfile"
    fail_run "$step" "$logfile" "$status" "$ARC_RETRY_DELAY" urgent "publishing paused by active rollback; Chrome $version not shipped"
  elif [[ "$status" != 0 ]]; then
    fail_run "$step" "$logfile" "$status"
  fi
  mark_done "$step"
  log_run "step publish passed"
  if [[ -s "$run_dir/publish-skipped" ]]; then
    arc_notify high "Arc Alive $(published_release_id) published to stable only" \
      "Chromium $version shipped on stable; beta was left unchanged. $(cat "$run_dir/publish-skipped")" || true
  fi
}

run_engine_push_step() {
  local step=engine_push logfile="$logs_dir/engine-push.log" attempt
  begin_step "$step"
  current_log="$logfile"
  printf '\n== engine push at %s ==\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "$logfile"
  check_engine_origin || fail_run "$step" "$logfile" 1
  if engine_tracked_changes; then
    printf 'release worktree has uncommitted tracked changes after the build:\n' >> "$logfile"
    engine_git status --short --untracked-files=no >> "$logfile" 2>&1 || true
    fail_run "$step" "$logfile" 1
  fi
  for attempt in 1 2 3; do
    fetch_engine_branch >> "$logfile" 2>&1 || fail_run "$step" "$logfile" 1
    rebase_engine_onto_origin "$logfile" "$step"
    if arc_run_with_timeout 300 git -C "$ARC_ENGINE_REPO" push origin "HEAD:refs/heads/$engine_branch" >> "$logfile" 2>&1; then
      mark_done "$step"
      log_run "step engine_push passed"
      return 0
    fi
    printf 'push attempt %s was rejected; refetching origin/%s\n' "$attempt" "$engine_branch" >> "$logfile"
  done
  fail_run "$step" "$logfile" 1
}

published_release_id() {
  if [[ -s "$run_dir/publish-release-id" ]]; then
    tr -d '[:space:]' < "$run_dir/publish-release-id"
    return 0
  fi
  printf '%s\n' "$version"
}

begin_step target
if ! write_target_json; then
  fail_run target "$run_log" 1
fi
mark_done target
guard_trees
sync_engine_tree

iteration=0
while :; do
  iteration=$((iteration + 1))
  if (( iteration > 30 )); then
    fail_run state_machine "$run_log" 1
  fi
  if ! step_done prebuild_gates; then
    run_prebuild_gates
    continue
  fi
  if ! step_done ublock_update; then
    run_ublock_update_step
    continue
  fi
  if ! step_done build; then
    run_build_step
    continue
  fi
  if ! step_done engine_commit; then
    run_engine_commit_step
    continue
  fi
  if ! step_done package; then
    check_superseded
    run_package_step
    continue
  fi
  if ! step_done postbuild_gates; then
    run_gate_set postbuild_gates "$POST_GATES"
    continue
  fi
  if ! step_done publish; then
    check_superseded
    run_publish_step
    continue
  fi
  if ! step_done engine_push; then
    run_engine_push_step
    continue
  fi
  break
done

arc_state_set "$state_file" status "done"
arc_state_set "$state_file" done_at "$(date +%s)"
arc_state_set "$state_file" retry_after 0
release_id="$(published_release_id)"
if [[ "$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-target.json" 2>/dev/null || true)" == "$version" ]]; then
  rm -f "$ARC_STATE_DIR/pending-target.json" "$ARC_STATE_DIR/pending/target.json"
fi
ublock_note=""
if [[ -f "$ARC_STATE_DIR/pending-ublock.json" && -f "$ARC_ENGINE_REPO/bundled-extensions/ublock-origin.json" ]]; then
  pending_ubo="$(jq -r '.version // empty' "$ARC_STATE_DIR/pending-ublock.json" 2>/dev/null || true)"
  current_ubo="$(jq -r '.version // empty' "$ARC_ENGINE_REPO/bundled-extensions/ublock-origin.json" 2>/dev/null || true)"
  if arc_ublock_version_valid "$pending_ubo" && arc_ublock_version_valid "$current_ubo" && \
    [[ "$(arc_ublock_version_cmp "$current_ubo" "$pending_ubo")" != -1 ]]; then
    rm -f "$ARC_STATE_DIR/pending-ublock.json"
  fi
fi
if [[ -f "$run_dir/ublock-update.json" ]]; then
  ubo_from="$(jq -r '.from // empty' "$run_dir/ublock-update.json")"
  ubo_to="$(jq -r '.to // empty' "$run_dir/ublock-update.json")"
  [[ -n "$ubo_from" && -n "$ubo_to" && "$ubo_from" != "$ubo_to" ]] && ublock_note=" Bundled uBlock Origin updated $ubo_from -> $ubo_to."
fi
arc_notify default "Arc Alive $release_id published" "Arc Alive $release_id published (Chromium $version).$ublock_note" || true
log_run "Chromium $version published as Arc Alive $release_id"
