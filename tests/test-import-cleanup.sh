#!/bin/bash
# The dylib deletes the Arc profile kept aside by arc-alive-import only after
# Arc has run with the imported data, and only a path it recognizes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-import-cleanup-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE"
clang -fobjc-arc -fmodules -O2 -Wall -mmacosx-version-min=13.0 -I"$ROOT/build" \
  -o "$TMPBASE/harness" "$ROOT/tests/importcleanup-harness.m" -framework Foundation
H="$TMPBASE/harness"

fail() { echo "FAIL: $*" >&2; exit 1; }

setup() {
  S="$TMPBASE/$1"
  SUPPORT="$S/Arc Alive"
  ARC="$S/Arc"
  ASIDE="$SUPPORT/Arc profile before import 2026-11-27-120000"
  mkdir -p "$SUPPORT" "$ARC" "$ASIDE/User Data/Default"
  echo old > "$ASIDE/User Data/Default/Cookies"
  printf '{"sidebar":{"containers":[{"global":{}},{"spaces":["SPACE-1",{}]}]}}' > "$ARC/StorableSidebar.json"
  record imported "$ASIDE"
}

record() {
  printf '{"version":1,"source":"dia","state":"%s","aside":"%s","profile":"%s","space_ids":["SPACE-1"],"imported_at":"x"}' \
    "$1" "$2" "$ARC" > "$SUPPORT/import-pending.json"
}

check() { KA_TEST_ARC_DIR="$ARC" "$H" check "$SUPPORT" "$ARC" 2>/dev/null; }

setup healthy
[ "$(check)" = deleted ] || fail "healthy import was not cleaned up"
[ ! -e "$ASIDE" ] || fail "aside profile still present"
[ ! -e "$SUPPORT/import-pending.json" ] || fail "record still present"
[ "$(check)" = no_record ] || fail "second check found a record"

setup unhealthy
printf '{"sidebar":{"containers":[{"global":{}},{"spaces":["OTHER",{}]}]}}' > "$ARC/StorableSidebar.json"
[ "$(check)" = unhealthy ] || fail "reset sidebar counted as healthy"
[ -e "$ASIDE/User Data/Default/Cookies" ] || fail "aside deleted although the import is gone"

setup broken
echo 'not json' > "$ARC/StorableSidebar.json"
[ "$(check)" = unhealthy ] || fail "unreadable sidebar counted as healthy"
[ -e "$ASIDE" ] || fail "aside deleted with an unreadable sidebar"

setup placing
record placing "$ASIDE"
[ "$(check)" = not_imported ] || fail "unfinished import was cleaned up"
[ -e "$ASIDE" ] || fail "aside deleted during an unfinished import"

setup outside
mkdir -p "$S/Elsewhere/Arc profile before import x"
record imported "$S/Elsewhere/Arc profile before import x"
[ "$(check)" = unsafe ] || fail "path outside the Arc Alive folder accepted"
[ -e "$S/Elsewhere/Arc profile before import x" ] || fail "outside path deleted"

setup wrongname
mkdir -p "$SUPPORT/Profile Backups"
record imported "$SUPPORT/Profile Backups"
[ "$(check)" = unsafe ] || fail "unrelated folder accepted"
[ -e "$SUPPORT/Profile Backups" ] || fail "unrelated folder deleted"

setup symlink
mv "$ASIDE" "$S/real-profile"
ln -s "$S/real-profile" "$ASIDE"
[ "$(check)" = unsafe ] || fail "symlinked aside accepted"
[ -e "$S/real-profile/User Data/Default/Cookies" ] || fail "symlink target deleted"

setup launch
[ "$(KA_TEST_ARC_DIR="$ARC" "$H" launch "$SUPPORT" "$ARC" 2>/dev/null)" = "done" ] || fail "launch hook did not clean up"
[ ! -e "$ASIDE" ] || fail "launch hook left the aside profile"

setup nolaunch
rm "$SUPPORT/import-pending.json"
[ "$(KA_TEST_ARC_DIR="$ARC" "$H" launch "$SUPPORT" "$ARC" 2>/dev/null)" = "done" ] || fail "launch without record"
[ -e "$ASIDE" ] || fail "aside deleted without a record"

echo "import cleanup tests passed"
