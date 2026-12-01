#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$ROOT/autorelease/watchdog/check.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

NOW_S=1796000000
HOUR=3600
failures=0

base_payload() {
  jq -r .payload "$ROOT/docs/update/v1/stable.json" | base64 -d
}

make_manifest() {
  local out=$1 filter=$2
  base_payload | jq -c "$filter" | base64 | tr -d '\n' | jq -R '{arc_alive_update: 1, payload: .}' > "$out"
}

make_dash() {
  local out=$1
  shift
  local entries=() item version milestone hours
  for item in "$@"; do
    IFS=: read -r version milestone hours <<< "$item"
    entries+=("{\"version\":\"$version\",\"milestone\":$milestone,\"time\":$(( (NOW_S - hours * HOUR) * 1000 ))}")
  done
  local IFS=,
  printf '[%s]\n' "${entries[*]}" > "$out"
}

run_check() {
  local state=$1 dash=$2 manifest=$3
  shift 3
  env FIXTURE_MODE=1 DRY_RUN=1 NOW="${NOW:-$NOW_S}" STATE_DIR="$state" \
    FIXTURE_CHROMIUMDASH="$dash" FIXTURE_LIVE_MANIFEST="$manifest" \
    AUTORELEASE_HEARTBEAT="${HEARTBEAT-$NOW_S}" LAST_COMMIT_TIME="${COMMIT_TIME:-$NOW_S}" \
    FIXTURE_FETCH_FAILURES="${FETCH_FAILURES:-}" "$@" "$CHECK" 2>&1
}

expect() {
  local name=$1 output=$2 pattern=$3
  if grep -Eq -- "$pattern" <<< "$output"; then
    printf 'ok   %s\n' "$name"
  else
    printf 'FAIL %s: expected /%s/ in:\n%s\n' "$name" "$pattern" "$output"
    failures=$((failures + 1))
  fi
}

expect_none() {
  local name=$1 output=$2 pattern=$3
  if grep -Eq -- "$pattern" <<< "$output"; then
    printf 'FAIL %s: unexpected /%s/ in:\n%s\n' "$name" "$pattern" "$output"
    failures=$((failures + 1))
  else
    printf 'ok   %s\n' "$name"
  fi
}

fresh_state() {
  local dir="$WORK/state-$1"
  rm -rf "$dir"
  mkdir -p "$dir"
  printf '%s\n' "$dir"
}

live="$WORK/live.json"
make_manifest "$live" '.'
live_version="$(base_payload | jq -r '.release.engine as $e | .engines[] | select(.serial == $e) | .chromium')"
IFS=. read -r lm lb lc ld <<< "$live_version"
newer_patch="$lm.$lb.$lc.$((ld + 1))"
next_milestone="$((lm + 1)).0.9000.10"
prev_milestone="$((lm - 1)).0.7000.200"

dash="$WORK/dash.json"

make_dash "$dash" "$live_version:$lm:100"
out="$(run_check "$(fresh_state same)" "$dash" "$live")"
expect_none 'up to date sends nothing' "$out" 'alert'

make_dash "$dash" "$newer_patch:$lm:6"
out="$(run_check "$(fresh_state young)" "$dash" "$live")"
expect_none 'behind under 12h sends nothing' "$out" 'alert'

make_dash "$dash" "$newer_patch:$lm:13"
state="$(fresh_state high)"
out="$(run_check "$state" "$dash" "$live")"
expect 'behind over 12h is high' "$out" "DRY_RUN alert key=behind-$newer_patch-high priority=high"
out="$(NOW=$((NOW_S + HOUR)) run_check "$state" "$dash" "$live")"
expect 'repeat within interval is suppressed' "$out" 'suppressed alert key=behind'
make_dash "$dash" "$newer_patch:$lm:49"
out="$(run_check "$state" "$dash" "$live")"
expect 'escalation to urgent is not suppressed by the high alert' "$out" 'DRY_RUN alert key=behind-[0-9.]+-urgent priority=urgent'

state="$(fresh_state future)"
printf '%s\n' "$((NOW_S + 365 * 24 * HOUR))" > "$state/alert-behind-$newer_patch-urgent"
out="$(run_check "$state" "$dash" "$live")"
expect 'a future alert timestamp does not suppress forever' "$out" 'DRY_RUN alert key=behind-[0-9.]+-urgent'

make_dash "$dash" "$lm.$lb.$lc.$((ld + 10)):$lm:13"
out="$(run_check "$(fresh_state numeric)" "$dash" "$live")"
expect 'patch numbers compare numerically' "$out" 'priority=high'

make_dash "$dash" "$lm.$lb.$lc.$((ld - 1)):$lm:200"
out="$(run_check "$(fresh_state older)" "$dash" "$live")"
expect_none 'live newer than stable sends nothing' "$out" 'alert'

make_dash "$dash" "$next_milestone:$((lm + 1)):1"
state="$(fresh_state milestone)"
out="$(run_check "$state" "$dash" "$live")"
expect 'new milestone asks for a manual update' "$out" "DRY_RUN alert key=milestone-$((lm + 1))-high priority=high"
make_dash "$dash" "$next_milestone:$((lm + 1)):49"
out="$(run_check "$state" "$dash" "$live")"
expect 'new milestone escalates to urgent after 48h' "$out" "DRY_RUN alert key=milestone-$((lm + 1))-urgent priority=urgent"
out="$(NOW=$((NOW_S + HOUR)) run_check "$state" "$dash" "$live")"
expect 'urgent new milestone repeat is suppressed' "$out" 'suppressed alert key=milestone-.*-urgent'

make_dash "$dash" "$prev_milestone:$((lm - 1)):1" "$newer_patch:$lm:20"
out="$(run_check "$(fresh_state order)" "$dash" "$live")"
expect 'newest version wins even when listed after an older milestone' "$out" "key=behind-$newer_patch-high"

ahead="$WORK/ahead.json"
make_manifest "$ahead" "(.release.engine) as \$e | .engines |= map(if .serial == \$e then .chromium = \"$next_milestone\" else . end)"
make_dash "$dash" "$newer_patch:$lm:100"
out="$(run_check "$(fresh_state ahead)" "$dash" "$ahead")"
expect_none 'live on a newer milestone than stable sends nothing' "$out" 'alert'

partial="$WORK/partial.json"
make_manifest "$partial" "(.release.engine) as \$e | .release.rollout_percent = 10 | .engines |= map(if .serial == \$e then .chromium = \"$newer_patch\" else .chromium = \"$live_version\" end)"
make_dash "$dash" "$newer_patch:$lm:13"
out="$(run_check "$(fresh_state partial)" "$dash" "$partial")"
expect 'partial rollout still counts as behind' "$out" "key=behind-$newer_patch-high"

held="$WORK/held.json"
make_manifest "$held" "(.release.engine) as \$e | .holds = [\$e] | .engines |= map(if .serial == \$e then .chromium = \"$newer_patch\" else .chromium = \"$live_version\" end)"
out="$(run_check "$(fresh_state held)" "$dash" "$held")"
expect 'held release engine counts as behind' "$out" "key=behind-$newer_patch-high"

orphan="$WORK/orphan.json"
make_manifest "$orphan" '.release.engine = 1'
make_dash "$dash" "$live_version:$lm:100"
state="$(fresh_state orphan)"
run_check "$state" "$dash" "$orphan" >/dev/null
run_check "$state" "$dash" "$orphan" >/dev/null
out="$(run_check "$state" "$dash" "$orphan")"
expect 'release engine missing from engines is a manifest failure' "$out" 'key=fetch-manifest'

state="$(fresh_state fetch)"
out="$(FETCH_FAILURES=chromiumdash run_check "$state" "$dash" "$live")"
expect_none 'one fetch failure is quiet' "$out" 'alert'
FETCH_FAILURES=chromiumdash run_check "$state" "$dash" "$live" >/dev/null
out="$(FETCH_FAILURES=chromiumdash run_check "$state" "$dash" "$live")"
expect 'three fetch failures alert' "$out" 'key=fetch-chromiumdash'

out="$(HEARTBEAT=$((NOW_S - 4 * HOUR)) run_check "$(fresh_state hb-old)" "$dash" "$live")"
expect 'stale heartbeat alerts' "$out" 'key=heartbeat'
out="$(HEARTBEAT='' run_check "$(fresh_state hb-missing)" "$dash" "$live")"
expect 'missing heartbeat alerts' "$out" 'key=heartbeat'
out="$(HEARTBEAT=$((NOW_S + 30 * 24 * HOUR)) run_check "$(fresh_state hb-future)" "$dash" "$live")"
expect 'far future heartbeat alerts' "$out" 'key=heartbeat'
out="$(HEARTBEAT=$((NOW_S - 2 * HOUR)) run_check "$(fresh_state hb-ok)" "$dash" "$live")"
expect_none 'recent heartbeat is quiet' "$out" 'alert'

out="$(COMMIT_TIME=$((NOW_S - 55 * 24 * HOUR)) run_check "$(fresh_state keepalive)" "$dash" "$live")"
expect 'old default branch warns before the schedule is disabled' "$out" 'key=schedule-keepalive'

workflow_text="$(cat "$ROOT/.github/workflows/autorelease-watchdog.yml")"
expect 'workflow reports watchdog failure' "$workflow_text" 'if: failure\(\)'
expect 'watchdog failure alert has the required title' "$workflow_text" 'Title: Arc Alive watchdog itself failed'

if (( failures > 0 )); then
  printf '%d watchdog test(s) failed\n' "$failures"
  exit 1
fi
printf 'all watchdog tests passed\n'
