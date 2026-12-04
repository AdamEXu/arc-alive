#!/bin/bash
set -euo pipefail

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "usage: autorelease/verify-live.sh RUN_DIR [PUBLISH_COMMIT]" >&2
  exit 2
fi
RUN_DIR="$(cd "$1" && pwd)"
PUBLISH_COMMIT="${2:-}"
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
require_var ARC_GH_REPO
command -v python3 >/dev/null 2>&1 || fail "python3 is required"
command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v curl >/dev/null 2>&1 || fail "curl is required"

[ -f "$RUN_DIR/release.json" ] || fail "release.json is missing"
[ -f "$RUN_DIR/build-id" ] || fail "build-id is missing"
ENGINE_SERIAL="$(jq -r '.engine_serial // empty' "$RUN_DIR/release.json")"
RELEASE_ID="$(jq -r '.release_id // empty' "$RUN_DIR/release.json")"
ASSET_URL="$(jq -r '.asset_url // empty' "$RUN_DIR/release.json")"
BUILD_ID="$(tr -d '[:space:]' < "$RUN_DIR/build-id")"
[ -n "$ENGINE_SERIAL" ] && [ -n "$RELEASE_ID" ] && [ -n "$ASSET_URL" ] || fail "release.json is incomplete"

WORK_DIR="$RUN_DIR/work/verify-live"
mkdir -p "$WORK_DIR"
rm -f "$WORK_DIR"/*.superseded "$WORK_DIR"/expected-*.json
TIMEOUT="${ARC_VERIFY_TIMEOUT:-900}"
INTERVAL="${ARC_VERIFY_INTERVAL:-15}"
DEADLINE=$(( $(date +%s) + TIMEOUT ))
CHANNELS="beta stable"
if [ -s "$RUN_DIR/publish-channels" ]; then
  CHANNELS="$(tr -s '[:space:]' ' ' < "$RUN_DIR/publish-channels" | sed 's/ $//')"
fi

if [ -n "$PUBLISH_COMMIT" ]; then
  for channel in $CHANNELS; do
    git -C "$ARC_DIST_REPO" show "$PUBLISH_COMMIT:docs/update/v1/$channel.json" > "$WORK_DIR/expected-$channel.json" \
      || fail "could not read $channel manifest at $PUBLISH_COMMIT"
  done
fi

payload_value() {
  jq -r "$2 // empty" "$1"
}

verify_source() {
  local channel="$1" label="$2" url="$3"
  local manifest="$WORK_DIR/$channel-$label.json" verified="$WORK_DIR/$channel-$label.verified.json"
  local engine release_id serial expected_serial live_engine_url
  if ! curl -fsSL --connect-timeout 10 --max-time 30 -H 'Cache-Control: no-cache' -o "$manifest" "$url?cache_bust=$(date +%s)-$$-$RANDOM" 2>/dev/null; then
    echo "could not fetch $label $channel manifest" >&2
    return 1
  fi
  if ! "$ARC_DIST_REPO/scripts/release-tool.sh" publish verify-envelope --envelope "$manifest" --channel "$channel" > "$verified" 2> "$WORK_DIR/$channel-$label.verifier.log"; then
    echo "client verifier rejected $label $channel manifest" >&2
    return 1
  fi
  serial="$(payload_value "$verified" '.payload.serial')"
  engine="$(payload_value "$verified" '.payload.release.engine')"
  release_id="$(payload_value "$verified" '.payload.release.id')"
  if [ -f "$WORK_DIR/expected-$channel.json" ]; then
    if cmp -s "$manifest" "$WORK_DIR/expected-$channel.json"; then
      release_id="$RELEASE_ID"
    else
      expected_serial="$(python3 -c 'import base64, json, sys; print(json.loads(base64.b64decode(json.load(open(sys.argv[1]))["payload"]))["serial"])' "$WORK_DIR/expected-$channel.json")"
      if [ -n "$serial" ] && [ "$serial" -gt "$expected_serial" ] && [ -n "$engine" ] && [ "$engine" -ge "$ENGINE_SERIAL" ]; then
        touch "$WORK_DIR/$channel-$label.superseded"
        return 0
      fi
      echo "$label $channel manifest serial $serial is not the published file (serial $expected_serial)" >&2
      return 1
    fi
  fi
  if [ "$engine" != "$ENGINE_SERIAL" ] || [ "$release_id" != "$RELEASE_ID" ]; then
    echo "$label $channel manifest still names release $release_id engine $engine" >&2
    return 1
  fi
  live_engine_url="$(jq -r --argjson serial "$ENGINE_SERIAL" '.payload.engines[] | select(.serial == $serial) | .asset.urls[0] // empty' "$verified" | head -n 1)"
  if [ "$live_engine_url" != "$ASSET_URL" ]; then
    echo "$label $channel manifest points engine $ENGINE_SERIAL at $live_engine_url, not $ASSET_URL" >&2
    return 1
  fi
}

verify_asset() {
  local download actual
  download="$WORK_DIR/downloaded-asset.zip"
  if [ -f "$download" ]; then
    actual="$(shasum -a 256 "$download" | awk '{print $1}')"
    [ "$actual" = "$BUILD_ID" ] && return 0
    rm -f "$download"
  fi
  if ! curl -fL --connect-timeout 15 --max-time 1200 -o "$download" "$ASSET_URL" 2>/dev/null; then
    rm -f "$download"
    echo "could not download $ASSET_URL" >&2
    return 1
  fi
  actual="$(shasum -a 256 "$download" | awk '{print $1}')"
  if [ "$actual" != "$BUILD_ID" ]; then
    rm -f "$download"
    echo "downloaded live asset sha256 $actual does not match $BUILD_ID" >&2
    return 1
  fi
}

verify_once() {
  local channel
  for channel in $CHANNELS; do
    verify_source "$channel" primary "https://arc.axu.dev/update/v1/$channel.json" || return 1
    verify_source "$channel" fallback "https://raw.githubusercontent.com/$ARC_GH_REPO/pages/update/v1/$channel.json" || return 1
  done
  verify_asset || return 1
}

while true; do
  if verify_once > "$WORK_DIR/last-attempt.log" 2>&1; then
    rm -f "$WORK_DIR/downloaded-asset.zip"
    if compgen -G "$WORK_DIR/*.superseded" >/dev/null; then
      echo "a newer verified manifest replaced release $RELEASE_ID on at least one source"
      exit 3
    fi
    echo "live $CHANNELS manifests verified for release $RELEASE_ID engine $ENGINE_SERIAL"
    exit 0
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    rm -f "$WORK_DIR/downloaded-asset.zip"
    tail -n 1 "$WORK_DIR/last-attempt.log" >&2 || true
    exit 1
  fi
  sleep "$INTERVAL"
done
