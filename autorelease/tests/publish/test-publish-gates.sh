#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/arc-publish-gates.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PIPELINE="$WORK/pipeline/autorelease"
mkdir -p "$PIPELINE/lib" "$PIPELINE/gates"
cp "$ROOT/autorelease/publish.sh" "$PIPELINE/publish.sh"
cp "$ROOT/autorelease/lib/release-meta.sh" "$PIPELINE/lib/release-meta.sh"

RUN_DIR="$WORK/run"
mkdir -p "$RUN_DIR/gates" "$RUN_DIR/assets"
printf 'not a real engine\n' > "$RUN_DIR/assets/ArcCore-test-arm64.zip"
ln "$RUN_DIR/assets/ArcCore-test-arm64.zip" "$RUN_DIR/engine-asset.zip"
SHA="$(shasum -a 256 "$RUN_DIR/engine-asset.zip" | awk '{print $1}')"
SIZE="$(wc -c < "$RUN_DIR/engine-asset.zip" | tr -d ' ')"
printf '%s\n' "$SHA" > "$RUN_DIR/build-id"
jq -n --arg sha "$SHA" --argjson size "$SIZE" '{serial: 2026120101, asset: {sha256: $sha, size: $size}}' > "$RUN_DIR/engine.json"
jq -n '{
  engine_serial: 2026120101,
  engine_name: "159.0.8154.35-r14",
  release_id: "2026.49.0",
  asset_name: "ArcCore-test-arm64.zip",
  asset_url: "https://github.com/AdamEXu/arc-alive/releases/download/engine-2026120101/ArcCore-test-arm64.zip",
  asset_path_in_run: "assets/ArcCore-test-arm64.zip",
  github_tag: "engine-2026120101"
}' > "$RUN_DIR/release.json"

failures=0
expect_status() {
  local expected="$1" label="$2" status=0
  ARC_DIST_REPO="$WORK/no-dist" ARC_GH_REPO="AdamEXu/arc-alive" ARC_RELEASE_KEY_DIR="$WORK/no-keys" HOME="$WORK/home" \
    "$PIPELINE/publish.sh" "$RUN_DIR" --dry-run > "$WORK/out.log" 2>&1 || status=$?
  if [ "$status" -ne "$expected" ]; then
    echo "FAIL $label: expected exit $expected, got $status" >&2
    cat "$WORK/out.log" >&2
    failures=1
  else
    echo "ok $label"
  fi
}

expect_status 2 "missing REQUIRED refuses"
: > "$PIPELINE/gates/REQUIRED"
expect_status 2 "empty REQUIRED refuses"
printf '\n  \n' > "$PIPELINE/gates/REQUIRED"
expect_status 2 "blank-only REQUIRED refuses"
printf '10-release-scope\n22-codesign\n' > "$PIPELINE/gates/REQUIRED"
expect_status 2 "missing pass files refuse"
printf 'pre\n' > "$RUN_DIR/gates/10-release-scope.pass"
printf 'pre\n' > "$RUN_DIR/gates/22-codesign.pass"
expect_status 2 "post-build gate passed with pre refuses"
printf '%s\n' "$SHA" > "$RUN_DIR/gates/10-release-scope.pass"
printf '%s\n' "$SHA" > "$RUN_DIR/gates/22-codesign.pass"
expect_status 2 "pre-build gate passed with the build id refuses"
printf 'pre\n' > "$RUN_DIR/gates/10-release-scope.pass"
printf '%s\n' "0000000000000000000000000000000000000000000000000000000000000000" > "$RUN_DIR/gates/22-codesign.pass"
expect_status 2 "post-build gate passed for another build refuses"
printf '%s\n' "$SHA" > "$RUN_DIR/gates/22-codesign.pass"
printf 'tampered\n' >> "$RUN_DIR/engine-asset.zip"
expect_status 1 "asset changed after gating fails before publishing"

if [ "$failures" -eq 0 ]; then
  echo "publish gate tests passed"
fi
exit "$failures"
