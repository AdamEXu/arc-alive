#!/usr/bin/env bash
set -euo pipefail

ARC_AUTORELEASE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARC_CONFIG="${ARC_CONFIG:-$HOME/.arc-autorelease/config.env}"
if [[ -f "$ARC_CONFIG" ]]; then
  # shellcheck disable=SC1090
  source "$ARC_CONFIG"
fi

ARC_T9="${ARC_T9:-/Volumes/T9}"
ARC_ENGINE_REPO="${ARC_ENGINE_REPO:-$ARC_T9/projects/arc-alive-release}"
ARC_CHROMIUM_SRC="${ARC_CHROMIUM_SRC:-$ARC_T9/chromium-release/src}"
ARC_OWNER_ENGINE_REPO="${ARC_OWNER_ENGINE_REPO:-$ARC_T9/projects/arc-alive}"
ARC_OWNER_CHROMIUM_SRC="${ARC_OWNER_CHROMIUM_SRC:-$ARC_T9/chromium/src}"
ARC_DIST_REPO="${ARC_DIST_REPO:-$(cd "$ARC_AUTORELEASE_ROOT/.." && pwd)}"
ARC_DEVELOPER_DIR="${ARC_DEVELOPER_DIR:-$ARC_T9/Xcode-26.3.app/Contents/Developer}"
ARC_STATE_DIR="${ARC_STATE_DIR:-$HOME/.arc-autorelease/state}"
ARC_NTFY_TOPIC="${ARC_NTFY_TOPIC:-}"
if [[ -z "$ARC_NTFY_TOPIC" && -f "$HOME/.arc-autorelease/ntfy-topic" ]]; then
  ARC_NTFY_TOPIC="$(tr -d '[:space:]' < "$HOME/.arc-autorelease/ntfy-topic")"
fi
ARC_RELEASE_KEY_DIR="${ARC_RELEASE_KEY_DIR:-$HOME/.arc-alive-release}"
ARC_SIGN_KEYCHAIN="${ARC_SIGN_KEYCHAIN:-$HOME/Library/Keychains/arc-alive-release.keychain-db}"
ARC_SIGN_KEYCHAIN_PASS_FILE="${ARC_SIGN_KEYCHAIN_PASS_FILE:-$HOME/.arc-autorelease/sign-keychain-password}"
ARC_SIGN_IDENTITY="${ARC_SIGN_IDENTITY:-Arc Alive Release Signing}"
ARC_VM_BASE="${ARC_VM_BASE:-alive-lab}"
ARC_ARC_BINARIES="${ARC_ARC_BINARIES:-$HOME/.arc-autorelease/arc-binaries}"
ARC_ARC_ARCHIVE="${ARC_ARC_ARCHIVE:-$ARC_T9/arc-archive/releases}"
TART_HOME="${TART_HOME:-$ARC_T9/tart}"
ARC_GH_REPO="${ARC_GH_REPO:-AdamEXu/arc-alive}"
ARC_ENGINE_GH_REPO="${ARC_ENGINE_GH_REPO:-AdamEXu/arc-alive-engine}"
ARC_CLAUDE="${ARC_CLAUDE:-$HOME/.local/bin/claude}"
ARC_CLAUDE_TOKEN_FILE="${ARC_CLAUDE_TOKEN_FILE:-$HOME/.arc-autorelease/claude-token}"
ARC_T3_BIN="${ARC_T3_BIN:-$HOME/.t3/bin/t3}"
ARC_MIN_T9_FREE_GB="${ARC_MIN_T9_FREE_GB:-100}"
ARC_MIN_ROOT_FREE_GB="${ARC_MIN_ROOT_FREE_GB:-20}"
ARC_WATCHDOG_WORKFLOW="${ARC_WATCHDOG_WORKFLOW:-autorelease-watchdog.yml}"
ARC_LIVE_MANIFEST_URL="${ARC_LIVE_MANIFEST_URL:-https://arc.axu.dev/update/v1/stable.json}"
ARC_CHROME_RELEASES_URL="${ARC_CHROME_RELEASES_URL:-https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Mac&num=1}"

export ARC_T9 ARC_ENGINE_REPO ARC_CHROMIUM_SRC ARC_OWNER_ENGINE_REPO ARC_OWNER_CHROMIUM_SRC ARC_DIST_REPO
export ARC_DEVELOPER_DIR ARC_STATE_DIR ARC_NTFY_TOPIC ARC_RELEASE_KEY_DIR ARC_SIGN_KEYCHAIN
export ARC_SIGN_KEYCHAIN_PASS_FILE ARC_SIGN_IDENTITY ARC_VM_BASE ARC_ARC_BINARIES ARC_ARC_ARCHIVE TART_HOME ARC_GH_REPO ARC_ENGINE_GH_REPO
export ARC_CLAUDE ARC_CLAUDE_TOKEN_FILE ARC_T3_BIN ARC_LIVE_MANIFEST_URL ARC_CHROME_RELEASES_URL
export PATH="$HOME/.local/bin:/opt/homebrew/bin:${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1

arc_claude_token() {
  local file="$ARC_CLAUDE_TOKEN_FILE" mode
  [[ -f "$file" ]] || return 0
  mode="$(stat -f %Lp "$file" 2>/dev/null || echo unknown)"
  if [[ "$mode" != 600 ]]; then
    echo "warning: $file is not mode 600; ignoring it" >&2
    return 0
  fi
  if grep -q '^CLAUDE_CODE_OAUTH_TOKEN=' "$file"; then
    sed -n 's/^CLAUDE_CODE_OAUTH_TOKEN=//p' "$file" | tail -1 | tr -d "\"' \r\n"
  else
    tr -d " \r\n" < "$file"
  fi
}

arc_disable_commit_signing() {
  local n="${GIT_CONFIG_COUNT:-0}"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  export "GIT_CONFIG_KEY_$n=commit.gpgsign" "GIT_CONFIG_VALUE_$n=false"
  export GIT_CONFIG_COUNT=$((n + 1))
}

arc_log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

arc_die() {
  echo "error: $*" >&2
  exit 1
}

arc_ensure_state_dirs() {
  mkdir -p "$ARC_STATE_DIR/runs" "$ARC_STATE_DIR/pending" "$HOME/.arc-autorelease/logs"
}

arc_state_get() {
  local file="$1" key="$2"
  if [[ -f "$file" ]]; then
    sed -n "s/^${key}=//p" "$file" | tail -1
  fi
}

arc_state_set() {
  local file="$1" key="$2" value="$3" tmp
  mkdir -p "$(dirname "$file")"
  tmp="$file.tmp.$$"
  {
    if [[ -f "$file" ]]; then
      grep -v "^${key}=" "$file" || true
    fi
    printf '%s=%s\n' "$key" "$value"
  } > "$tmp"
  mv "$tmp" "$file"
}

arc_state_unset() {
  local file="$1" key="$2" tmp
  [[ -f "$file" ]] || return 0
  tmp="$file.tmp.$$"
  grep -v "^${key}=" "$file" > "$tmp" || true
  mv "$tmp" "$file"
}

arc_is_version() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

arc_version_cmp() {
  local a="$1" b="$2" i x y
  arc_is_version "$a" && arc_is_version "$b" || return 2
  local IFS=.
  # shellcheck disable=SC2206
  local pa=($a) pb=($b)
  for i in 0 1 2 3; do
    x=$((10#${pa[$i]}))
    y=$((10#${pb[$i]}))
    if (( x > y )); then echo 1; return 0; fi
    if (( x < y )); then echo -1; return 0; fi
  done
  echo 0
}

arc_version_milestone() {
  printf '%s\n' "${1%%.*}"
}

arc_live_engine_info() {
  jq -er '
    (if type == "object" and (.payload | type) == "string" then (.payload | @base64d | fromjson) else . end) as $o
    | ($o.engines // []) as $engines
    | if ($engines | length) == 0 then error("no engines") else . end
    | (($o.release // {}).engine) as $sel
    | ([$engines[] | select(.serial == $sel)] + $engines)[0] as $e
    | ($e.name // "" | tostring) as $name
    | (if ($e.chromium // "") != "" then ($e.chromium | tostring)
       elif ($name | test("-r")) then ($name | sub("-r[^-]*$"; ""))
       else error("no chromium version") end) as $chromium
    | [$chromium, $name, ($e.serial // "" | tostring), (($o.release // {}).id // "" | tostring)] | @tsv
  ' "$1"
}

arc_free_gb() {
  local kb
  kb="$(df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }')"
  [[ "$kb" =~ ^[0-9]+$ ]] || return 1
  echo $((kb / 1048576))
}

arc_disk_shortage() {
  local t9_free root_free problems=""
  if t9_free="$(arc_free_gb "$ARC_T9")"; then
    (( t9_free >= ARC_MIN_T9_FREE_GB )) || problems="$ARC_T9 has ${t9_free} GB free (needs ${ARC_MIN_T9_FREE_GB} GB)"
  else
    problems="could not read free space on $ARC_T9"
  fi
  if root_free="$(arc_free_gb /)"; then
    (( root_free >= ARC_MIN_ROOT_FREE_GB )) || problems="${problems:+$problems; }the Side B system disk has ${root_free} GB free (needs ${ARC_MIN_ROOT_FREE_GB} GB)"
  else
    problems="${problems:+$problems; }could not read free space on /"
  fi
  [[ -n "$problems" ]] || return 1
  printf '%s\n' "$problems"
}

arc_real_path() {
  (cd "$1" 2>/dev/null && pwd -P)
}

arc_check_owned_trees() {
  local engine chromium owner_engine owner_chromium
  engine="$(arc_real_path "$ARC_ENGINE_REPO")" || { echo "release engine worktree missing: $ARC_ENGINE_REPO"; return 1; }
  chromium="$(arc_real_path "$ARC_CHROMIUM_SRC")" || { echo "release Chromium checkout missing: $ARC_CHROMIUM_SRC"; return 1; }
  owner_engine="$(arc_real_path "$ARC_OWNER_ENGINE_REPO" || printf '%s' "$ARC_OWNER_ENGINE_REPO")"
  owner_chromium="$(arc_real_path "$ARC_OWNER_CHROMIUM_SRC" || printf '%s' "$ARC_OWNER_CHROMIUM_SRC")"
  case "$engine/" in
    "$owner_engine/"*) echo "ARC_ENGINE_REPO $engine is the owner's live engine tree"; return 1 ;;
  esac
  case "$chromium/" in
    "$owner_chromium/"*) echo "ARC_CHROMIUM_SRC $chromium is the owner's live Chromium tree"; return 1 ;;
  esac
  case "$owner_engine/" in
    "$engine/"*) echo "ARC_ENGINE_REPO $engine contains the owner's live engine tree"; return 1 ;;
  esac
  case "$owner_chromium/" in
    "$chromium/"*) echo "ARC_CHROMIUM_SRC $chromium contains the owner's live Chromium tree"; return 1 ;;
  esac
  if [[ -f "$engine/scripts/env.local.sh" ]] && grep -qE "$owner_chromium([^/[:alnum:]_-]|$)" "$engine/scripts/env.local.sh"; then
    echo "$engine/scripts/env.local.sh points at the owner's live Chromium tree"
    return 1
  fi
  return 0
}

arc_lock_status() {
  local lockdir="$1" pattern="${2:-}" pid args age now mtime
  if [[ ! -d "$lockdir" ]]; then
    return 1
  fi
  if [[ ! -f "$lockdir/pid" ]]; then
    now="$(date +%s)"
    mtime="$(stat -f %m "$lockdir" 2>/dev/null || echo "$now")"
    age=$((now - mtime))
    if (( age < 60 )); then
      return 0
    fi
    return 2
  fi
  pid="$(cat "$lockdir/pid" 2>/dev/null || true)"
  if [[ -z "$pid" || ! "$pid" =~ ^[0-9]+$ ]]; then
    return 2
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    return 2
  fi
  if [[ -n "$pattern" ]]; then
    args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
    if [[ "$args" != *"$pattern"* ]]; then
      return 2
    fi
  fi
  return 0
}

arc_lock_cleanup_stale() {
  local lockdir="$1"
  rm -f "$lockdir/pid" "$lockdir/pgid" "$lockdir/version"
  rmdir "$lockdir" 2>/dev/null || return 1
}

arc_lock_acquire() {
  local lockdir="$1" pattern="${2:-}" status
  if mkdir "$lockdir" 2>/dev/null; then
    printf '%s\n' "$$" > "$lockdir/pid"
    return 0
  fi
  status=0
  arc_lock_status "$lockdir" "$pattern" || status=$?
  if [[ "$status" -eq 2 ]]; then
    arc_lock_cleanup_stale "$lockdir" || true
    if mkdir "$lockdir" 2>/dev/null; then
      printf '%s\n' "$$" > "$lockdir/pid"
      return 0
    fi
  fi
  return 1
}

arc_lock_release() {
  local lockdir="$1" pid
  [[ -d "$lockdir" ]] || return 0
  pid="$(cat "$lockdir/pid" 2>/dev/null || true)"
  if [[ "$pid" == "$$" ]]; then
    rm -f "$lockdir/pid" "$lockdir/pgid" "$lockdir/version"
    rmdir "$lockdir" 2>/dev/null || true
  fi
}

arc_group_members() {
  ps -ax -o pid=,pgid=,args= 2>/dev/null | awk -v g="$1" '$2 == g { print }'
}

arc_reap_process_group() {
  local pgid="$1" members waited=0
  [[ "$pgid" =~ ^[0-9]+$ ]] && (( pgid > 1 )) || return 0
  members="$(arc_group_members "$pgid")"
  [[ -n "$members" ]] || return 0
  case "$members" in
    *"$ARC_AUTORELEASE_ROOT"*|*"$ARC_ENGINE_REPO"*|*"$ARC_CHROMIUM_SRC"*|*"$ARC_STATE_DIR"*) ;;
    *) return 0 ;;
  esac
  printf 'stopping processes left by the interrupted run (process group %s):\n%s\n' "$pgid" "$members"
  kill -TERM -- "-$pgid" 2>/dev/null || true
  while [[ -n "$(arc_group_members "$pgid")" ]] && (( waited < 30 )); do
    sleep 1
    waited=$((waited + 1))
  done
  if [[ -n "$(arc_group_members "$pgid")" ]]; then
    kill -KILL -- "-$pgid" 2>/dev/null || true
  fi
}

arc_notify() {
  "$ARC_AUTORELEASE_ROOT/notify.sh" "$@"
}

arc_notify_throttled() {
  local key="$1" interval="$2" level="$3" title="$4" message="$5" file now last
  file="$ARC_STATE_DIR/notified-$key"
  now="$(date +%s)"
  last="$(cat "$file" 2>/dev/null || echo 0)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  (( now - last >= interval )) || return 0
  arc_notify "$level" "$title" "$message" || return
  mkdir -p "$ARC_STATE_DIR"
  printf '%s\n' "$now" > "$file"
}

arc_clear_throttle() {
  rm -f "$ARC_STATE_DIR/notified-$1"
}

arc_send_heartbeat() {
  [[ "${ARC_SKIP_HEARTBEAT:-0}" == 1 ]] && return 0
  local now last_file last
  now="$(date +%s)"
  last_file="$ARC_STATE_DIR/heartbeat-at"
  last="$(cat "$last_file" 2>/dev/null || echo 0)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if (( now - last < 1800 )); then
    return 0
  fi
  mkdir -p "$ARC_STATE_DIR"
  if arc_run_with_timeout 30 gh variable set AUTORELEASE_HEARTBEAT -R "$ARC_GH_REPO" --body "$now" >/dev/null 2>&1; then
    printf '%s\n' "$now" > "$last_file"
  else
    return 1
  fi
}

arc_tail_log() {
  local file="$1" lines="${2:-12}"
  if [[ -f "$file" ]]; then
    tail -n "$lines" "$file" | tail -c 2500
  fi
}

arc_descendants() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null || true); do
    arc_descendants "$child"
    echo "$child"
  done
}

arc_kill_tree() {
  local root="$1" pids
  pids="$(arc_descendants "$root") $root"
  # shellcheck disable=SC2086
  kill -TERM $pids 2>/dev/null || true
  sleep 5
  pids="$(arc_descendants "$root") $root"
  # shellcheck disable=SC2086
  kill -KILL $pids 2>/dev/null || true
}

arc_run_with_timeout() {
  local seconds="$1" cmd_pid watcher_pid status marker
  shift
  marker="$(mktemp "${TMPDIR:-/tmp}/arc-timeout.XXXXXX")"
  rm -f "$marker"
  "$@" < /dev/null &
  cmd_pid=$!
  (
    trap 'exit 0' TERM
    waited=0
    while (( waited < seconds )); do
      sleep 1 &
      wait $! || exit 0
      waited=$((waited + 1))
      kill -0 "$cmd_pid" 2>/dev/null || exit 0
    done
    : > "$marker"
    arc_kill_tree "$cmd_pid"
  ) &
  watcher_pid=$!
  status=0
  wait "$cmd_pid" || status=$?
  kill -TERM "$watcher_pid" 2>/dev/null || true
  wait "$watcher_pid" 2>/dev/null || true
  if [[ -e "$marker" ]]; then
    rm -f "$marker"
    echo "timed out after $seconds seconds: $1" >&2
    return 124
  fi
  return "$status"
}
