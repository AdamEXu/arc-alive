#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib/common.sh
# shellcheck disable=SC1091
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"
# shellcheck source=lib/claude.sh
# shellcheck disable=SC1091
source "$ARC_AUTORELEASE_ROOT/lib/claude.sh"

usage() {
  echo "usage: $0 [--no-load] [--no-ntfy]" >&2
}

no_load=0
no_ntfy=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-load) no_load=1 ;;
    --no-ntfy) no_ntfy=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
  shift
done

config_dir="$HOME/.arc-autorelease"
config_file="$config_dir/config.env"
launch_agents="$HOME/Library/LaunchAgents"
dist_repo="$(cd "$ARC_AUTORELEASE_ROOT/.." && pwd)"

mkdir -p "$config_dir" "$ARC_STATE_DIR/runs" "$ARC_STATE_DIR/pending" "$config_dir/logs" "$launch_agents"
chmod 700 "$config_dir" 2>/dev/null || true

if [[ ! -f "$config_file" ]]; then
  cp "$ARC_AUTORELEASE_ROOT/config.example.env" "$config_file"
  chmod 600 "$config_file"
  python3 - "$config_file" "$dist_repo" <<'PY'
import sys
path, repo = sys.argv[1:3]
text = open(path, encoding='utf-8').read()
lines = [('ARC_DIST_REPO="${ARC_DIST_REPO:-' + repo + '}"') if line.startswith('ARC_DIST_REPO=') else line for line in text.splitlines()]
open(path, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
PY
  echo "created $config_file"
else
  echo "kept existing $config_file"
fi

# shellcheck disable=SC1090
source "$config_file"
mkdir -p "$ARC_STATE_DIR/runs" "$ARC_STATE_DIR/pending" "$config_dir/logs"

arc_cache_matches() {
  python3 -I - "$dist_repo/known-releases.txt" "$ARC_ARC_BINARIES" <<'PY' >/dev/null 2>&1
import hashlib, os, sys
known, directory = sys.argv[1:]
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
PY
}

arc_cache_detail=""
fill_arc_binary_cache() {
  local archive="$ARC_ARC_ARCHIVE" staging log_file
  if arc_cache_matches; then
    echo "verified Arc binary cache in $ARC_ARC_BINARIES"
    return 0
  fi
  if [[ ! -d "$archive" ]]; then
    arc_cache_detail="archive $archive missing; put the Arc release zips listed in known-releases.txt in an archive directory and run: ARC_ARC_ARCHIVE=/path/to/arc-release-archive autorelease/install-sideb.sh --no-load --no-ntfy"
    return 1
  fi
  staging="$config_dir/arc-binaries.staging.$$"
  log_file="$config_dir/logs/arc-binaries-install.log"
  mkdir -p "$staging"
  echo "filling the Arc binary cache from $archive"
  if ! "$dist_repo/scripts/fetch-arc-binaries.sh" --archive-dir "$archive" --output-dir "$staging" > "$log_file" 2>&1; then
    python3 - "$staging" <<'PY'
import shutil, sys
shutil.rmtree(sys.argv[1], ignore_errors=True)
PY
    arc_cache_detail="extraction or hash verification failed; see $log_file, fix the archive, then run: autorelease/install-sideb.sh --no-load --no-ntfy"
    return 1
  fi
  python3 - "$staging" "$ARC_ARC_BINARIES" <<'PY'
import os, shutil, sys
staging, cache = sys.argv[1:]
if os.path.isdir(cache):
    shutil.rmtree(cache)
os.makedirs(os.path.dirname(cache), exist_ok=True)
os.replace(staging, cache)
PY
  if arc_cache_matches; then
    echo "filled and verified Arc binary cache in $ARC_ARC_BINARIES"
    return 0
  fi
  arc_cache_detail="cache verification failed after extraction; fix the archive, then run: autorelease/install-sideb.sh --no-load --no-ntfy"
  return 1
}

arc_cache_status=0
fill_arc_binary_cache || arc_cache_status=$?

render_plist() {
  local template="$1" target="$2" tmp
  tmp="$target.tmp.$$"
  python3 - "$template" "$tmp" "$HOME" "$ARC_AUTORELEASE_ROOT" <<'PY'
import sys
src, dst, home, root = sys.argv[1:5]
text = open(src, encoding='utf-8').read()
text = text.replace('__HOME__', home).replace('__ARC_AUTORELEASE_ROOT__', root)
open(dst, 'w', encoding='utf-8').write(text)
PY
  mv "$tmp" "$target"
}

render_plist "$ARC_AUTORELEASE_ROOT/launchd/com.arcalive.autorelease.poll.plist" "$launch_agents/com.arcalive.autorelease.poll.plist"
render_plist "$ARC_AUTORELEASE_ROOT/launchd/com.arcalive.autorelease.awake.plist" "$launch_agents/com.arcalive.autorelease.awake.plist"

load_agent() {
  local plist="$1" label attempt
  label="$(basename "$plist" .plist)"
  if launchctl print "gui/$UID/$label" >/dev/null 2>&1; then
    launchctl bootout "gui/$UID/$label" >/dev/null 2>&1 || true
  fi
  for attempt in 1 2 3 4 5; do
    if launchctl bootstrap "gui/$UID" "$plist" 2>/dev/null; then
      return 0
    fi
    sleep "$attempt"
  done
  return 1
}

load_failed=0
if [[ "$no_load" == 0 ]]; then
  load_agent "$launch_agents/com.arcalive.autorelease.poll.plist" || load_failed=$((load_failed + 1))
  load_agent "$launch_agents/com.arcalive.autorelease.awake.plist" || load_failed=$((load_failed + 1))
  if (( load_failed == 0 )); then
    echo "loaded launchd jobs"
  else
    echo "launchd load failed for $load_failed job(s); self-check continues"
  fi
else
  echo "skipped launchd load"
fi

register_t3_project() {
  local out
  [[ -x "$ARC_T3_BIN" && -d "$ARC_ENGINE_REPO" ]] || return 0
  out="$(arc_run_with_timeout 30 "$ARC_T3_BIN" thread list --project "$ARC_ENGINE_REPO" --json 2>&1)" && return 0
  [[ "$out" == *"No T3 Code project matches"* ]] || return 0
  if arc_run_with_timeout 30 "$ARC_T3_BIN" project add "$ARC_ENGINE_REPO" --title "Arc Alive release tree" >/dev/null 2>&1; then
    echo "registered $ARC_ENGINE_REPO as a T3 project"
  else
    echo "could not register $ARC_ENGINE_REPO as a T3 project"
  fi
}
register_t3_project

failures=0
warnings=0
report() {
  local status="$1" name="$2" detail="${3:-}"
  if [[ "$status" == PASS ]]; then
    printf 'PASS  %s\n' "$name"
  elif [[ "$status" == SKIP ]]; then
    printf 'SKIP  %s\n' "$name"
  elif [[ "$status" == WARN ]]; then
    printf 'WARN  %s%s\n' "$name" "${detail:+: $detail}"
    warnings=$((warnings + 1))
  else
    printf 'FAIL  %s%s\n' "$name" "${detail:+: $detail}"
    failures=$((failures + 1))
  fi
}

check_file() {
  local name="$1" path="$2"
  if [[ -e "$path" ]]; then report PASS "$name"; else report FAIL "$name" "$path missing"; fi
}

check_exec() {
  local name="$1" path="$2"
  if [[ -x "$path" ]]; then report PASS "$name"; else report FAIL "$name" "$path not executable"; fi
}

check_git_tree() {
  local name="$1" path="$2"
  if [[ -d "$path" ]] && git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    report PASS "$name"
  else
    report FAIL "$name" "$path is not a git worktree"
  fi
}

echo
echo "self-check:"
check_file "config file" "$config_file"
missing_vars=""
for var in ARC_T9 ARC_ENGINE_REPO ARC_CHROMIUM_SRC ARC_DIST_REPO ARC_DEVELOPER_DIR ARC_STATE_DIR ARC_NTFY_TOPIC ARC_RELEASE_KEY_DIR ARC_SIGN_KEYCHAIN ARC_SIGN_KEYCHAIN_PASS_FILE ARC_SIGN_IDENTITY ARC_VM_BASE ARC_ARC_BINARIES ARC_ARC_ARCHIVE TART_HOME ARC_GH_REPO ARC_ENGINE_GH_REPO; do
  if [[ -z "${!var:-}" ]]; then
    missing_vars="${missing_vars:+$missing_vars }$var"
  fi
done
if [[ -z "$missing_vars" ]]; then report PASS "config variables"; else report FAIL "config variables" "$missing_vars unset"; fi
if [[ "$arc_cache_status" == 0 ]]; then report PASS "Arc binary cache"; else report FAIL "Arc binary cache" "$arc_cache_detail"; fi

check_exec "poll.sh" "$ARC_AUTORELEASE_ROOT/poll.sh"
check_exec "ublock-check.sh" "$ARC_AUTORELEASE_ROOT/ublock-check.sh"
check_exec "run.sh" "$ARC_AUTORELEASE_ROOT/run.sh"
check_exec "notify.sh" "$ARC_AUTORELEASE_ROOT/notify.sh"
check_exec "package-engine.sh" "$ARC_AUTORELEASE_ROOT/package-engine.sh"
check_exec "publish.sh" "$ARC_AUTORELEASE_ROOT/publish.sh"
check_file "gates REQUIRED" "$ARC_AUTORELEASE_ROOT/gates/REQUIRED"
check_file "release key" "$ARC_RELEASE_KEY_DIR/release.ed25519.json"
check_file "release delegation" "$ARC_RELEASE_KEY_DIR/delegation.json"
check_file "signing keychain" "$ARC_SIGN_KEYCHAIN"
check_file "signing keychain password file" "$ARC_SIGN_KEYCHAIN_PASS_FILE"
check_file "Xcode 26.3 developer dir" "$ARC_DEVELOPER_DIR"
check_git_tree "distribution repository" "$ARC_DIST_REPO"
if [[ "$(git -C "$ARC_DIST_REPO" symbolic-ref --short HEAD 2>/dev/null || true)" == main ]]; then
  report PASS "distribution repository on main"
else
  report FAIL "distribution repository on main" "publish.sh only publishes from main"
fi
check_git_tree "release engine worktree" "$ARC_ENGINE_REPO"
check_git_tree "release Chromium checkout" "$ARC_CHROMIUM_SRC"
if owned_problem="$(arc_check_owned_trees)"; then
  report PASS "release trees are not the owner's live trees"
else
  report FAIL "release trees are not the owner's live trees" "$owned_problem"
fi
engine_upstream="$(git -C "$ARC_ENGINE_REPO" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
if [[ "$engine_upstream" =~ ^origin/chromium-[0-9]+-stable$ ]]; then
  report PASS "release engine upstream ($engine_upstream)"
else
  report FAIL "release engine upstream" "expected origin/chromium-<milestone>-stable, got ${engine_upstream:-none}"
fi
engine_origin="$(git -C "$ARC_ENGINE_REPO" remote get-url origin 2>/dev/null || true)"
if [[ "$engine_origin" == *"github.com"[/:]"$ARC_ENGINE_GH_REPO"* ]]; then
  report PASS "release engine origin"
else
  report FAIL "release engine origin" "origin is ${engine_origin:-unset}, expected github.com/$ARC_ENGINE_GH_REPO"
fi
if shortage="$(arc_disk_shortage)"; then
  report FAIL "free disk space" "$shortage"
else
  report PASS "free disk space"
fi
if pmset -g ps 2>/dev/null | head -1 | grep -q 'AC Power'; then
  report PASS "on AC power"
else
  report FAIL "on AC power" "caffeinate -s only prevents sleep on AC power"
fi
if [[ -d "$ARC_ENGINE_REPO" ]] && git -C "$ARC_ENGINE_REPO" var GIT_COMMITTER_IDENT >/dev/null 2>&1; then
  report PASS "engine git committer identity"
else
  report FAIL "engine git committer identity" "git cannot determine a committer identity"
fi
pipeline_commit_check() {
  local scratch key value out signing=unconfigured
  [[ -d "$ARC_ENGINE_REPO" ]] || { echo "FAIL:$ARC_ENGINE_REPO is missing"; return; }
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/arc-commit-check.XXXXXX")"
  git init -q "$scratch"
  for key in commit.gpgsign gpg.format gpg.program gpg.ssh.program user.signingkey user.name user.email; do
    if value="$(git -C "$ARC_ENGINE_REPO" config --get "$key" 2>/dev/null)"; then
      git -C "$scratch" config "$key" "$value"
    fi
  done
  if [[ "$(git -C "$scratch" config --get commit.gpgsign)" == true ]]; then
    if git -C "$scratch" commit -q --allow-empty -m "Arc Alive signing probe" >/dev/null 2>&1; then
      signing=works
    else
      signing=broken
    fi
  fi
  if out="$(git -c commit.gpgsign=false -C "$scratch" commit -q --allow-empty -m "Arc Alive pipeline commit self-check" 2>&1)" &&
    ! git -C "$scratch" cat-file commit HEAD | grep -q '^gpgsig'; then
    echo "PASS:$signing"
  else
    echo "FAIL:an unsigned commit under the $ARC_ENGINE_REPO git config failed: $(printf '%s' "$out" | tail -c 300)"
  fi
  rm -rf "$scratch"
}
commit_check="$(pipeline_commit_check)"
case "$commit_check" in
  PASS:works) report PASS "pipeline engine commits (unsigned by design; commit.gpgsign=true in the release repo is overridden)" ;;
  PASS:broken) report PASS "pipeline engine commits (unsigned: the release repo asks for signing but this Mac cannot sign, so the pipeline overrides it)" ;;
  PASS:*) report PASS "pipeline engine commits (unsigned)" ;;
  *) report FAIL "pipeline engine commits" "${commit_check#FAIL:}" ;;
esac
check_exec "jq" /opt/homebrew/bin/jq
check_exec "tart" /opt/homebrew/bin/tart
check_exec "claude" "$ARC_CLAUDE"
if command -v python3 >/dev/null 2>&1; then report PASS "python3"; else report FAIL "python3" "not on PATH"; fi

if arc_run_with_timeout 30 gh auth status --active --hostname github.com >/dev/null 2>&1; then
  report PASS "gh authentication"
else
  report FAIL "gh authentication" "gh auth status failed"
fi
watchdog_state="$(arc_run_with_timeout 30 gh api "repos/$ARC_GH_REPO/actions/workflows/$ARC_WATCHDOG_WORKFLOW" --jq .state 2>/dev/null)" || watchdog_state="not found on the default branch or unreadable"
if [[ "$watchdog_state" == active ]]; then
  report PASS "GitHub watchdog workflow active"
else
  report FAIL "GitHub watchdog workflow active" "state is ${watchdog_state:-unknown}"
fi

claude_status="$(mktemp "${TMPDIR:-/tmp}/arc-claude-status.XXXXXX")"
if arc_claude_health_check "$claude_status"; then
  report PASS "unattended claude call ($ARC_CLAUDE_MODEL, fixer flags)"
else
  report FAIL "unattended claude call" "$(arc_tail_log "$claude_status" 3)"
fi
rm -f "$claude_status" "$claude_status.err"
if t3_problem="$(arc_t3_preflight "$ARC_ENGINE_REPO")"; then
  report PASS "T3 Code reachable for fixer threads"
else
  report WARN "T3 Code reachable for fixer threads" "$t3_problem; the fixer falls back to claude -p"
fi

if [[ -w "$ARC_STATE_DIR" ]]; then
  report PASS "state directory writable"
else
  report FAIL "state directory writable" "$ARC_STATE_DIR is not writable"
fi

if [[ "$no_ntfy" == 1 ]]; then
  report SKIP "ntfy test message"
else
  if [[ -n "${ARC_NTFY_TOPIC:-}" ]] && "$ARC_AUTORELEASE_ROOT/notify.sh" default "Arc Alive autorelease installer self-check" "Installer self-check sent at $(date -u '+%Y-%m-%dT%H:%M:%SZ')." >/dev/null 2>&1; then
    report PASS "ntfy test message"
  else
    report FAIL "ntfy test message" "could not post to the configured topic"
  fi
fi

if [[ "$no_load" == 0 ]]; then
  if launchctl print "gui/$UID/com.arcalive.autorelease.poll" >/dev/null 2>&1; then report PASS "poll launchd job"; else report FAIL "poll launchd job" "not loaded"; fi
  if launchctl print "gui/$UID/com.arcalive.autorelease.awake" >/dev/null 2>&1; then report PASS "awake launchd job"; else report FAIL "awake launchd job" "not loaded"; fi
fi

echo
if (( failures == 0 )); then
  if (( warnings == 0 )); then echo "self-check passed"; else echo "self-check passed with $warnings warning(s)"; fi
  exit 0
fi
echo "self-check failed: $failures check(s) failed"
exit 1
