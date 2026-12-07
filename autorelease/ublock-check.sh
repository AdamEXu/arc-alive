#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib/common.sh
# shellcheck disable=SC1091
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"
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

ARC_UBO_RELEASES_URL="${ARC_UBO_RELEASES_URL:-https://api.github.com/repos/gorhill/uBlock/releases?per_page=100}"
pending_file="$ARC_STATE_DIR/pending-ublock.json"
last_file="$ARC_STATE_DIR/ublock-last-check.json"
feed_file=""

cleanup() {
  [[ -z "$feed_file" || -n "${ARC_UBO_RELEASES_JSON_FILE:-}" ]] || rm -f "$feed_file"
}
trap cleanup EXIT

write_last() {
  local status="$1" detail="$2" latest="${3:-}" bundled="${4:-}"
  [[ "$dry_run" == 1 ]] && return 0
  arc_ensure_state_dirs
  jq -n \
    --arg time "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    --arg status "$status" \
    --arg detail "$detail" \
    --arg latest "$latest" \
    --arg bundled "$bundled" \
    '{time:$time,status:$status,detail:$detail,latest:$latest,bundled:$bundled}' \
    > "$last_file.tmp.$$"
  mv "$last_file.tmp.$$" "$last_file"
}

fail_check() {
  write_last error "$*"
  printf '%s\n' "$*" >&2
  exit 1
}

if [[ -n "${ARC_UBO_RELEASES_JSON_FILE:-}" ]]; then
  feed_file="$ARC_UBO_RELEASES_JSON_FILE"
else
  feed_file="$(mktemp "${TMPDIR:-/tmp}/arc-ubo-releases.XXXXXX")"
  if ! arc_run_with_timeout 60 curl -fsS --max-time 30 -H 'Accept: application/vnd.github+json' -H 'User-Agent: arc-alive-autorelease' "$ARC_UBO_RELEASES_URL" > "$feed_file" 2>/dev/null; then
    fail_check "could not read the uBlock Origin GitHub release feed"
  fi
fi

selection="$(arc_ublock_select_stable "$feed_file" 2>/dev/null)" || fail_check "no stable uBlock Origin release with a Chromium zip was found"
latest="$(jq -r '.version' <<<"$selection")"
arc_ublock_version_valid "$latest" || fail_check "the selected uBlock Origin version is invalid: $latest"
latest_digest="$(jq -r '.digest' <<<"$selection")"
[[ "$latest_digest" =~ ^[0-9a-f]{64}$ ]] || fail_check "GitHub published no SHA-256 digest for uBlock Origin $latest"

if [[ ! -d "$ARC_ENGINE_REPO/.git" && ! -f "$ARC_ENGINE_REPO/.git" ]]; then
  fail_check "release engine worktree $ARC_ENGINE_REPO is absent"
fi
upstream="$(git -C "$ARC_ENGINE_REPO" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
[[ "$upstream" =~ ^origin/chromium-[0-9]+-stable$ ]] || fail_check "release engine upstream is ${upstream:-unset}, expected origin/chromium-<milestone>-stable"
branch="${upstream#origin/}"
if [[ "$dry_run" != 1 ]] && ! arc_lock_status "$ARC_STATE_DIR/run.lock" "run.sh"; then
  if ! arc_run_with_timeout 90 git -C "$ARC_ENGINE_REPO" fetch origin "+refs/heads/$branch:refs/remotes/origin/$branch" >/dev/null 2>&1; then
    printf 'warning: could not fetch origin/%s; comparing with the local ref\n' "$branch" >&2
  fi
fi
pin_json="$(git -C "$ARC_ENGINE_REPO" show "refs/remotes/origin/$branch:bundled-extensions/ublock-origin.json" 2>/dev/null)" || \
  fail_check "refs/remotes/origin/$branch has no bundled uBlock Origin pin"
bundled="$(jq -r '.version // empty' <<<"$pin_json")"
arc_ublock_version_valid "$bundled" || fail_check "the bundled uBlock Origin pin version is invalid: $bundled"

cmp="$(arc_ublock_version_cmp "$latest" "$bundled")"
if (( cmp <= 0 )); then
  if [[ "$dry_run" != 1 && -f "$pending_file" ]]; then
    pending_version="$(jq -r '.version // empty' "$pending_file" 2>/dev/null || true)"
    if [[ -n "$pending_version" ]]; then
      pending_cmp="$(arc_ublock_version_cmp "$pending_version" "$bundled" 2>/dev/null || echo error)"
      if [[ "$pending_cmp" != 1 ]]; then
        rm -f "$pending_file"
      fi
    fi
  fi
  write_last current "bundled uBlock Origin is current" "$latest" "$bundled"
  printf 'no update: bundled uBlock Origin %s is current (latest stable %s)\n' "$bundled" "$latest"
  exit 0
fi

if [[ "$dry_run" != 1 ]]; then
  arc_ensure_state_dirs
  jq -n \
    --arg version "$latest" \
    --arg bundled "$bundled" \
    --arg asset_name "$(jq -r '.asset_name' <<<"$selection")" \
    --arg url "$(jq -r '.url' <<<"$selection")" \
    --arg digest "$latest_digest" \
    --arg release_url "$(jq -r '.release_url' <<<"$selection")" \
    --arg published_at "$(jq -r '.published_at' <<<"$selection")" \
    --arg detected_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    '{version:$version,bundled_version:$bundled,asset_name:$asset_name,url:$url,digest:$digest,release_url:$release_url,published_at:$published_at,detected_at:$detected_at}' \
    > "$pending_file.tmp.$$"
  mv "$pending_file.tmp.$$" "$pending_file"
fi
write_last update-available "bundled uBlock Origin is older than the latest stable" "$latest" "$bundled"
printf 'update available: bundled uBlock Origin %s -> latest stable %s\n' "$bundled" "$latest"
