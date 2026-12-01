#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local version milestone previous hash live_manifest live_version
  version="$(target_version)"
  milestone="$(target_milestone)"
  previous="$(target_field previous_version)"
  hash="$(target_hash)"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "target version is not a Chromium version: $version"
  [ "$milestone" = "${version%%.*}" ] || die "target milestone $milestone does not match version $version"
  [[ "$previous" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "previous version is not a Chromium version: $previous"
  [ "${previous%%.*}" = "$milestone" ] || die "previous version $previous is not in milestone $milestone"
  [[ "$hash" =~ ^[0-9a-f]{40}$ ]] || die "target chromium_hash is not a lowercase sha1: $hash"
  [ -n "${ARC_DIST_REPO:-}" ] || die "ARC_DIST_REPO is not set"
  live_manifest="$ARC_DIST_REPO/docs/update/v1/stable.json"
  [ -f "$live_manifest" ] || die "published stable manifest missing: $live_manifest"
  live_version="$(decode_manifest_payload "$live_manifest" | python3 -c 'import json,sys; print(json.load(sys.stdin)["engines"][0]["chromium"])')" || die "could not decode $live_manifest"
  [ "${live_version%%.*}" = "$milestone" ] || die "published engine $live_version is not in target milestone $milestone"
  python3 - "$version" "$previous" "$live_version" <<'PY' || die "target version must be newer than the previous and published versions in the same milestone"
import sys
def parts(v):
    return tuple(int(x) for x in v.split('.'))
target, previous, live = map(parts, sys.argv[1:4])
if not (target > previous and target > live):
    raise SystemExit(1)
PY
  echo "target $version, previous $previous, published $live_version, milestone $milestone"
}

gate_finish main pre
