#!/bin/bash
# LaunchDarkly's background save of its connection status must announce the
# change on the main thread; every other save keeps its thread.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-defaults-test.$$"
cleanup() {
  status=$?
  defaults delete arc-alive-defaults-harness >/dev/null 2>&1 || true
  if [ "$status" = 0 ]; then
    rm -rf "$TMPBASE"
  else
    echo "test files kept at $TMPBASE" >&2
  fi
}
trap cleanup EXIT
mkdir -p "$TMPBASE"
clang -fobjc-arc -fmodules -O2 -Wall -mmacosx-version-min=13.0 \
  -o "$TMPBASE/arc-alive-defaults-harness" "$ROOT/tests/defaults-harness.m" -framework Foundation
H="$TMPBASE/arc-alive-defaults-harness"
LD_KEY=com.launchDarkly.ConnectionInformationStore.connectionInformationKey

fail() { echo "FAIL: $*" >&2; exit 1; }

[ "$("$H" original "$LD_KEY" 2>/dev/null)" = background ] || fail "the unpatched save did not announce in the background"
[ "$("$H" installed "$LD_KEY" 2>/dev/null)" = main ] || fail "LaunchDarkly's save did not announce on the main thread"
[ "$("$H" installed someOtherKey 2>/dev/null)" = background ] || fail "an unrelated save was moved"

echo "defaults tests passed"
