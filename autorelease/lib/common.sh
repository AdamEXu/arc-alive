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
ARC_DIST_REPO="${ARC_DIST_REPO:-$(cd "$ARC_AUTORELEASE_ROOT/.." && pwd)}"
ARC_DEVELOPER_DIR="${ARC_DEVELOPER_DIR:-/Applications/Xcode-26.3.app/Contents/Developer}"
ARC_STATE_DIR="${ARC_STATE_DIR:-$HOME/.arc-autorelease/state}"
ARC_NTFY_TOPIC="${ARC_NTFY_TOPIC:-}"
ARC_RELEASE_KEY_DIR="${ARC_RELEASE_KEY_DIR:-$HOME/.arc-alive-release}"
ARC_SIGN_KEYCHAIN="${ARC_SIGN_KEYCHAIN:-$HOME/Library/Keychains/arc-alive-release.keychain-db}"
ARC_SIGN_KEYCHAIN_PASS_FILE="${ARC_SIGN_KEYCHAIN_PASS_FILE:-$HOME/.arc-autorelease/sign-keychain-password}"
ARC_SIGN_IDENTITY="${ARC_SIGN_IDENTITY:-Arc Alive Release Signing}"
ARC_VM_HOST="${ARC_VM_HOST:-alive-lab}"
TART_HOME="${TART_HOME:-$ARC_T9/tart}"
ARC_GH_REPO="${ARC_GH_REPO:-AdamEXu/arc-alive}"
ARC_ENGINE_GH_REPO="${ARC_ENGINE_GH_REPO:-AdamEXu/arc-alive-engine}"
ARC_CLAUDE="${ARC_CLAUDE:-$HOME/.local/bin/claude}"

export ARC_T9 ARC_ENGINE_REPO ARC_CHROMIUM_SRC ARC_DIST_REPO ARC_DEVELOPER_DIR ARC_STATE_DIR
export ARC_NTFY_TOPIC ARC_RELEASE_KEY_DIR ARC_SIGN_KEYCHAIN ARC_SIGN_KEYCHAIN_PASS_FILE ARC_SIGN_IDENTITY
export ARC_VM_HOST TART_HOME ARC_GH_REPO ARC_ENGINE_GH_REPO ARC_CLAUDE
export PATH="$HOME/.local/bin:/opt/homebrew/bin:${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"

if [[ -f "$HOME/.arc-autorelease/claude-token" ]]; then
  token_mode="$(stat -f %Lp "$HOME/.arc-autorelease/claude-token" 2>/dev/null || echo unknown)"
  if [[ "$token_mode" == 600 ]]; then
    if grep -q '^CLAUDE_CODE_OAUTH_TOKEN=' "$HOME/.arc-autorelease/claude-token"; then
      # shellcheck disable=SC1091
      source "$HOME/.arc-autorelease/claude-token"
    else
      CLAUDE_CODE_OAUTH_TOKEN="$(cat "$HOME/.arc-autorelease/claude-token")"
    fi
    export CLAUDE_CODE_OAUTH_TOKEN
  else
    echo "warning: $HOME/.arc-autorelease/claude-token is not mode 600; ignoring it" >&2
  fi
fi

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

arc_version_cmp() {
  python3 - "$1" "$2" <<'PY'
import sys

def parts(v):
    try:
        p = [int(x) for x in v.split('.')]
    except ValueError:
        raise SystemExit(2)
    if len(p) != 4:
        raise SystemExit(2)
    return p

a, b = parts(sys.argv[1]), parts(sys.argv[2])
print((a > b) - (a < b))
PY
}

arc_version_milestone() {
  printf '%s\n' "${1%%.*}"
}

arc_live_engine_info() {
  python3 - "$1" <<'PY'
import base64
import json
import sys

with open(sys.argv[1], encoding='utf-8') as f:
    outer = json.load(f)
obj = outer
if isinstance(outer, dict) and isinstance(outer.get('payload'), str):
    obj = json.loads(base64.b64decode(outer['payload']).decode('utf-8'))
engines = obj.get('engines') or []
if not engines:
    raise SystemExit(2)
selected = None
release_engine = (obj.get('release') or {}).get('engine')
for engine in engines:
    if engine.get('serial') == release_engine:
        selected = engine
        break
if selected is None:
    selected = engines[0]
name = str(selected.get('name') or '')
chromium = str(selected.get('chromium') or '')
if not chromium and '-r' in name:
    chromium = name.rsplit('-r', 1)[0]
if not chromium:
    raise SystemExit(2)
print('%s\t%s\t%s' % (chromium, name, selected.get('serial') or ''))
PY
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
  rm -f "$lockdir/pid"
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
    rm -f "$lockdir/pid"
    rmdir "$lockdir" 2>/dev/null || true
  fi
}

arc_notify() {
  "$ARC_AUTORELEASE_ROOT/notify.sh" "$@" || true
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

arc_run_with_timeout() {
  local seconds="$1"
  shift
  python3 - "$seconds" "$@" <<'PY'
import subprocess
import sys

timeout = float(sys.argv[1])
command = sys.argv[2:]
try:
    result = subprocess.run(command, timeout=timeout)
    raise SystemExit(result.returncode)
except subprocess.TimeoutExpired:
    raise SystemExit(124)
PY
}
