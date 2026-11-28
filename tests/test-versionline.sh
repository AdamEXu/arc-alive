#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-versionline-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE"

clang -fobjc-arc -fmodules -O1 -g -Wall -mmacosx-version-min=13.0 -I"$ROOT/build" \
  -o "$TMPBASE/versionline-harness" "$ROOT/tests/versionline-harness.m" -framework Foundation -framework AppKit
"$TMPBASE/versionline-harness"
