#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
export TZ=America/Los_Angeles
# shellcheck source=../../lib/release-meta.sh
source "$ROOT/autorelease/lib/release-meta.sh"

failures=0
assert_eq() {
  local expected="$1" actual="$2" label="$3"
  if [ "$actual" != "$expected" ]; then
    echo "FAIL $label: expected $expected, got $actual" >&2
    failures=1
  else
    echo "ok $label"
  fi
}

epoch_at() {
  python3 - "$1" "$2" <<'PY'
import sys
from datetime import datetime
from zoneinfo import ZoneInfo
print(int(datetime.fromisoformat(sys.argv[1]).replace(tzinfo=ZoneInfo(sys.argv[2])).timestamp()))
PY
}

e20261127="$(epoch_at 2026-11-27T19:44:00 America/Los_Angeles)"
e20261128="$(epoch_at 2026-11-28T08:00:00 America/Los_Angeles)"
e20261129="$(epoch_at 2026-11-29T08:04:00 America/Los_Angeles)"
e20261130="$(epoch_at 2026-11-30T23:25:00 America/Los_Angeles)"

assert_eq "2026 48" "$(release_meta_year_week "$e20261127")" "week number for first release"
assert_eq "2026.48.0" "$(release_meta_next_release_id "$e20261127")" "first release id"
assert_eq "2026.48.1" "$(release_meta_next_release_id "$e20261127" 2026.48.0)" "second release id"
assert_eq "2026.48.7" "$(release_meta_next_release_id "$e20261130" 2026.48.0 2026.48.1 2026.48.2 2026.48.3 2026.48.4 2026.48.5 2026.48.6)" "release id after 2026.48.6"
assert_eq "2026.49.0" "$(release_meta_next_release_id "$(epoch_at 2026-12-03T00:01:00 America/Los_Angeles)" 2026.48.7)" "release id resets in a new week"

assert_eq "2026112701" "$(release_meta_next_engine_serial "$e20261127" 0)" "first engine serial"
assert_eq "2026112702" "$(release_meta_next_engine_serial "$e20261127" 2026112701)" "second same-day engine serial"
assert_eq "2026112801" "$(release_meta_next_engine_serial "$e20261128" 2026112702)" "next-day engine serial"
assert_eq "2026112901" "$(release_meta_next_engine_serial "$e20261129" 2026112801)" "r9 engine serial"
assert_eq "2026112902" "$(release_meta_next_engine_serial "$e20261129" 2026112901)" "r12 engine serial"
assert_eq "2026113001" "$(release_meta_next_engine_serial "$e20261130" 2026112902)" "r13 engine serial"

assert_eq "32026112801" "$(release_meta_next_manifest_serial "$e20261127" 0)" "first manifest serial"
assert_eq "32026112802" "$(release_meta_next_manifest_serial "$e20261127" 32026112801)" "second same-day manifest serial"
assert_eq "32026112901" "$(release_meta_next_manifest_serial "$e20261129" 32026112804)" "next-day manifest serial"
assert_eq "32026120101" "$(release_meta_next_manifest_serial "$e20261130" 32026113001)" "after-midnight-UTC manifest serial"

assert_eq "2" "$(release_meta_next_release_sequence 100001)" "sequence after first release"
assert_eq "9" "$(release_meta_next_release_sequence 100008)" "sequence after 2026.48.7"
assert_eq "100002" "$(release_meta_build_for_sequence 2)" "build for sequence 2"
assert_eq "100009" "$(release_meta_build_for_sequence 9)" "build for sequence 9"

scan_r1='Release 159.0.8154.34 r1: external framework'
assert_eq "2" "$(printf '%s\n' "$scan_r1" | release_meta_next_engine_revision 159)" "revision after r1"
scan_r2='Release 159.0.8154.34 r1: external framework
Release 159.0.8154.34 r2: display version'
assert_eq "3" "$(printf '%s\n' "$scan_r2" | release_meta_next_engine_revision 159)" "revision after r2"
scan_r8="$scan_r2
Release 159.0.8154.34 r3: rollback metadata
Release 159.0.8154.34 r4 candidate: validation
Release 159.0.8154.34 r5 candidate: validation
Release 159.0.8154.34 r6 candidate: validation
Release 159.0.8154.34 r7: accessibility hardening
Release 159.0.8154.34 r8: accessibility hardening"
assert_eq "9" "$(printf '%s\n' "$scan_r8" | release_meta_next_engine_revision 159)" "r9 chosen after unreleased r4 to r8"
scan_r13="$scan_r8
Release 159.0.8154.34 r9: unread stream data and VoiceOver launch
Release 159.0.8154.34 r10: Manifest V2 and bundled uBlock Origin
Release 159.0.8154.34 r11: bundled uBO coexistence and Safety Check
Release 159.0.8154.34 r12: restored tabs load at once
Release 159.0.8154.34 r13 candidate: Web Store uBlock Origin moves to the bundled copy"
assert_eq "14" "$(printf '%s\n' "$scan_r13" | release_meta_next_engine_revision 159)" "r14 chosen after r13 candidate"
assert_eq "159.0.8154.35-r14" "$(release_meta_engine_name 159.0.8154.35 14)" "hypothetical 159.0.8154.35 engine name"
assert_eq "1" "$(printf '%s\n' "$scan_r13" | release_meta_next_engine_revision 160)" "revision restarts at a new milestone"

if [ "$failures" -eq 0 ]; then
  echo "release metadata tests passed"
fi
exit "$failures"
