#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local checker dist licenses
  gate_unpack_engine
  checker="$ARC_ENGINE_REPO/tests/check_framework.py"
  require_file "$checker" "engine framework checker missing: $checker"
  dist="$(dirname "$FRAMEWORK_DIR")"
  licenses="$FRAMEWORK_DIR/Versions/A/Resources/licenses"
  for name in LICENSE NOTICE LICENSE.chromium about_credits.html; do
    require_file "$licenses/$name" "signed framework is missing Resources/licenses/$name"
    cp "$licenses/$name" "$dist/$name"
  done
  if [ -d "$licenses/uBlock-Origin" ]; then
    rm -rf "$dist/uBlock-Origin"
    ditto "$licenses/uBlock-Origin" "$dist/uBlock-Origin"
  fi
  if ! run_bounded 600 env CHROMIUM_TAG="$(target_version)" python3 -B "$checker" "$FRAMEWORK_DIR"; then
    die "tests/check_framework.py failed"
  fi
  echo "check_framework.py passed"
}

gate_finish main build
