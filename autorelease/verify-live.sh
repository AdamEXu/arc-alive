#!/bin/bash
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: autorelease/verify-live.sh RUN_DIR" >&2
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

fail() {
  echo "error: $*" >&2
  exit 1
}

require_var() {
  local name="$1"
  [ -n "${!name:-}" ] || fail "$name is not set"
}

require_var ARC_DIST_REPO
command -v python3 >/dev/null 2>&1 || fail "python3 is required"
command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v curl >/dev/null 2>&1 || fail "curl is required"

[ -f "$RUN_DIR/release.json" ] || fail "release.json is missing"
[ -f "$RUN_DIR/build-id" ] || fail "build-id is missing"
ENGINE_SERIAL="$(jq -r '.engine_serial // empty' "$RUN_DIR/release.json")"
RELEASE_ID="$(jq -r '.release_id // empty' "$RUN_DIR/release.json")"
BUILD_ID="$(tr -d '[:space:]' < "$RUN_DIR/build-id")"
[ -n "$ENGINE_SERIAL" ] && [ -n "$RELEASE_ID" ] || fail "release.json is incomplete"

WORK_DIR="$RUN_DIR/work/verify-live"
mkdir -p "$WORK_DIR"
TIMEOUT="${ARC_VERIFY_TIMEOUT:-900}"
INTERVAL="${ARC_VERIFY_INTERVAL:-15}"
DEADLINE=$(( $(date +%s) + TIMEOUT ))

verify_channel() {
  local channel="$1"
  local nonce manifest verified engine release_id asset_url
  nonce="$(date +%s%N 2>/dev/null || date +%s)"
  manifest="$WORK_DIR/$channel.json"
  verified="$WORK_DIR/$channel.verified.json"
  if ! curl -fsSL --connect-timeout 10 --max-time 30 -o "$manifest" "https://arc.axu.dev/update/v1/$channel.json?cache_bust=$nonce" 2>/dev/null; then
    echo "could not fetch live $channel manifest" >&2
    return 1
  fi
  if ! "$ARC_DIST_REPO/scripts/release-tool.sh" publish verify-envelope --envelope "$manifest" --channel "$channel" > "$verified" 2> "$WORK_DIR/$channel.verifier.log"; then
    echo "client verifier rejected live $channel manifest" >&2
    return 1
  fi
  engine="$(jq -r '.payload.release.engine // empty' "$verified")"
  release_id="$(jq -r '.payload.release.id // empty' "$verified")"
  if [ "$engine" != "$ENGINE_SERIAL" ] || [ "$release_id" != "$RELEASE_ID" ]; then
    echo "live $channel manifest still names release $release_id engine $engine" >&2
    return 1
  fi
  asset_url="$(jq -r --argjson serial "$ENGINE_SERIAL" '.payload.engines[] | select(.serial == $serial) | .asset.urls[0] // empty' "$verified" | head -n 1)"
  [ -n "$asset_url" ] || { echo "live $channel manifest has no asset URL for engine $ENGINE_SERIAL" >&2; return 1; }
  printf '%s\n' "$asset_url" > "$WORK_DIR/$channel.asset-url"
}

verify_asset() {
  local asset_url download actual
  asset_url="$(cat "$WORK_DIR/stable.asset-url")"
  download="$WORK_DIR/downloaded-asset.zip"
  if [ -f "$download" ]; then
    actual="$(shasum -a 256 "$download" | awk '{print $1}')"
    [ "$actual" = "$BUILD_ID" ] && return 0
    rm -f "$download"
  fi
  if ! curl -fL --retry 1 --connect-timeout 15 --max-time 600 -o "$download" "$asset_url" 2>/dev/null; then
    echo "could not download the asset referenced by the live manifest" >&2
    return 1
  fi
  actual="$(shasum -a 256 "$download" | awk '{print $1}')"
  if [ "$actual" != "$BUILD_ID" ]; then
    echo "downloaded live asset sha256 $actual does not match $BUILD_ID" >&2
    return 1
  fi
}

verify_once() {
  verify_channel stable || return 1
  verify_channel beta || return 1
  if ! cmp -s "$WORK_DIR/stable.asset-url" "$WORK_DIR/beta.asset-url"; then
    echo "beta and stable reference different engine asset URLs" >&2
    return 1
  fi
  verify_asset || return 1
}

while true; do
  if verify_once > "$WORK_DIR/last-attempt.log" 2>&1; then
    echo "live beta and stable manifests verified for engine $ENGINE_SERIAL"
    exit 0
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    tail -n 1 "$WORK_DIR/last-attempt.log" >&2 || true
    exit 1
  fi
  sleep "$INTERVAL"
done
