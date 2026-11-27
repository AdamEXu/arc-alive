#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-updateui-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE"

CFLAGS=(-fobjc-arc -fmodules -O1 -g -Wall -mmacosx-version-min=13.0 -I"$ROOT/build" -framework Foundation)

clang "${CFLAGS[@]}" -o "$TMPBASE/updateui-harness" "$ROOT/tests/updateui-harness.m" "$ROOT/src/updatestandin.m"
"$TMPBASE/updateui-harness" "$TMPBASE/fake"

SPARKLE="${KA_TEST_SPARKLE:-}"
if [ -z "$SPARKLE" ] && [ -n "${KA_TEST_ARC_APP:-}" ]; then
  SPARKLE="$KA_TEST_ARC_APP/Contents/Frameworks/Sparkle.framework/Sparkle"
fi
if [ -n "$SPARKLE" ]; then
  clang "${CFLAGS[@]}" -DKA_TEST_REAL_SPARKLE=1 -o "$TMPBASE/updateui-harness-sparkle" "$ROOT/tests/updateui-harness.m" "$ROOT/src/updatestandin.m"
  KA_TEST_SPARKLE="$SPARKLE" "$TMPBASE/updateui-harness-sparkle" "$TMPBASE/real"
else
  echo "real Sparkle run skipped (set KA_TEST_ARC_APP to an Arc.app to run it)"
fi
