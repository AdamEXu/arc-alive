#!/usr/bin/env bash
set -euo pipefail

CHROMIUMDASH_URL=${CHROMIUMDASH_URL:-'https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Mac&num=20'}
LIVE_MANIFEST_URL=${LIVE_MANIFEST_URL:-'https://arc.axu.dev/update/v1/stable.json'}
STATE_DIR=${STATE_DIR:-${TMPDIR:-/tmp}/arc-alive-watchdog-state}
FIXTURE_MODE=${FIXTURE_MODE:-0}
FIXTURE_FETCH_FAILURES=${FIXTURE_FETCH_FAILURES:-}
FIXTURE_CHROMIUMDASH=${FIXTURE_CHROMIUMDASH:-}
FIXTURE_LIVE_MANIFEST=${FIXTURE_LIVE_MANIFEST:-}
DRY_RUN=${DRY_RUN:-0}
NTFY_TOPIC=${NTFY_TOPIC:-}
AUTORELEASE_HEARTBEAT=${AUTORELEASE_HEARTBEAT:-}
LAST_COMMIT_TIME=${LAST_COMMIT_TIME:-}
NOW=${NOW:-$(date +%s)}

send_failures=0

is_integer() {
  case $1 in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

valid_version() {
  [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

fixture_failure_matches() {
  case $FIXTURE_FETCH_FAILURES in
    both|all) return 0 ;;
  esac
  case ",$FIXTURE_FETCH_FAILURES," in
    *,"$1",*) return 0 ;;
  esac
  return 1
}

fetch_once() {
  local name=$1 url=$2 fixture=$3 output=$4
  if [[ $FIXTURE_MODE == 1 ]]; then
    if fixture_failure_matches "$name"; then
      return 1
    fi
    [[ -n $fixture ]] || return 1
    cat "$fixture" > "$output"
  else
    curl -fsS --max-time 20 -o "$output" "$url"
  fi
}

fetch_source() {
  local name=$1 url=$2 fixture=$3 output=$4 attempt
  for attempt in 1 2 3; do
    if fetch_once "$name" "$url" "$fixture" "$output" && jq empty "$output" >/dev/null 2>&1; then
      return 0
    fi
    if [[ $attempt -lt 3 && $FIXTURE_MODE != 1 ]]; then
      sleep 2
    fi
  done
  return 1
}

alert_file() {
  printf '%s/alert-%s\n' "$STATE_DIR" "$1"
}

send_alert() {
  local key=$1 priority=$2 title=$3 body=$4 interval=$5
  local file last tags
  file=$(alert_file "$key")
  last=0
  if [[ -f $file ]]; then
    last=$(cat "$file")
    is_integer "$last" || last=0
    (( last <= NOW )) || last=0
  fi
  if (( last > 0 && NOW - last < interval )); then
    printf 'suppressed alert key=%s priority=%s title=%s\n' "$key" "$priority" "$title"
    return 0
  fi
  tags=warning
  if [[ $priority == urgent ]]; then
    tags=rotating_light
  fi
  if [[ $DRY_RUN == 1 ]]; then
    printf 'DRY_RUN alert key=%s priority=%s title=%s\n' "$key" "$priority" "$title"
    printf '%s\n' "$NOW" > "$file"
    return 0
  fi
  if curl -fsS --max-time 20 --retry 2 --retry-all-errors -o /dev/null \
    -H "Title: $title" \
    -H "Priority: $priority" \
    -H "Tags: $tags" \
    -d "$body" \
    "https://ntfy.sh/$NTFY_TOPIC"; then
    printf '%s\n' "$NOW" > "$file"
    printf 'sent alert key=%s priority=%s title=%s\n' "$key" "$priority" "$title"
  else
    printf 'failed to send alert key=%s priority=%s title=%s\n' "$key" "$priority" "$title" >&2
    send_failures=$((send_failures + 1))
  fi
}

failure_count_file() {
  printf '%s/fail-%s\n' "$STATE_DIR" "$1"
}

record_fetch_success() {
  printf '0\n' > "$(failure_count_file "$1")"
}

record_fetch_failure() {
  local name=$1 label=$2 count=0 file
  file=$(failure_count_file "$name")
  if [[ -f $file ]]; then
    count=$(cat "$file")
    is_integer "$count" || count=0
  fi
  count=$((count + 1))
  printf '%s\n' "$count" > "$file"
  if (( count >= 3 )); then
    send_alert "fetch-$name" default "Arc Alive watchdog cannot reach $label" \
      "$label has been unreachable or invalid for $count consecutive watchdog runs." 21600
  fi
}

parse_chromiumdash() {
  jq -er '
    [ .[]
      | select((.version | type) == "string" and (.version | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$"))
               and (.milestone | type) == "number" and (.time | type) == "number") ]
    | if length == 0 then error("no valid chromiumdash release") else . end
    | max_by(.version | split(".") | map(tonumber))
    | [.version, (.milestone | floor | tostring), (.time | floor | tostring)] | @tsv
  ' "$1"
}

parse_live_manifest() {
  jq -er '
    def vkey: split(".") | map(tonumber);
    def valid_engine: (.chromium | type) == "string" and (.chromium | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$")) and (.serial | type) == "number";
    .payload
    | @base64d
    | fromjson
    | . as $p
    | ($p.holds // []) as $holds
    | ($p.release.rollout_percent // 0) as $rollout
    | [ $p.engines[] | select(.serial == $p.release.engine) ][0] as $current
    | if ($current == null or ($current | valid_engine | not)) then error("release engine missing from engines") else . end
    | if ($rollout >= 100 and ($holds | index($current.serial) | not)) then
        [$current.chromium, "full"]
      else
        ([ $p.engines[] | select(valid_engine and .serial != $current.serial and (.serial as $s | $holds | index($s) | not)) ]
          | max_by(.chromium | vkey)) as $fallback
        | if $fallback == null then error("no fully shipped engine") else . end
        | [$fallback.chromium, "partial \($current.chromium) at \($rollout)%" + (if ($holds | index($current.serial)) then " (held)" else "" end)]
      end
    | @tsv
  ' "$1"
}

version_lt() {
  local IFS=.
  local -a left right
  local i x y
  read -r -a left <<< "$1"
  read -r -a right <<< "$2"
  for i in 0 1 2 3; do
    x=${left[i]:-0}
    y=${right[i]:-0}
    if (( 10#$x < 10#$y )); then
      return 0
    fi
    if (( 10#$x > 10#$y )); then
      return 1
    fi
  done
  return 1
}

first_seen() {
  local file seen
  file=$STATE_DIR/seen-$1
  seen=
  if [[ -f $file ]]; then
    seen=$(cat "$file")
  fi
  if ! is_integer "$seen" || (( seen > NOW )); then
    seen=$NOW
    printf '%s\n' "$seen" > "$file"
  fi
  printf '%s\n' "$seen"
}

check_versions() {
  local chrome_version=$1 chrome_milestone=$2 chrome_time=$3 live_version=$4 live_status=$5
  local live_milestone released seen age age_hours priority interval title body note
  live_milestone=${live_version%%.*}
  released=$((chrome_time / 1000))
  seen=$(first_seen "$chrome_version")
  (( seen < released )) && released=$seen
  age=$((NOW - released))
  (( age < 0 )) && age=0
  age_hours=$((age / 3600))
  note=
  if [[ $live_status != full ]]; then
    note=" The newest release is not fully shipped: $live_status."
  fi
  if (( chrome_milestone > live_milestone )); then
    priority=high
    interval=86400
    if (( age > 172800 )); then
      priority=urgent
      interval=7200
    fi
    title="Chrome milestone $chrome_milestone is out; Arc needs a manual milestone update"
    body="Chrome Stable is milestone $chrome_milestone at $chrome_version (${age_hours}h), while Arc Alive is on $live_version.$note"
    send_alert "milestone-$chrome_milestone-$priority" "$priority" "$title" "$body" "$interval"
    return 0
  fi
  if (( chrome_milestone == live_milestone )) && version_lt "$live_version" "$chrome_version" && (( age > 43200 )); then
    priority=high
    interval=21600
    if (( age > 172800 )); then
      priority=urgent
      interval=7200
    fi
    title="Arc Alive behind Chrome Stable: live $live_version, stable $chrome_version, for ${age_hours}h"
    body="Chrome Stable $chrome_version has been available for ${age_hours}h, while Arc Alive is on $live_version.$note"
    send_alert "behind-$chrome_version-$priority" "$priority" "$title" "$body" "$interval"
  fi
}

check_heartbeat() {
  local age age_hours title body
  if [[ -z $AUTORELEASE_HEARTBEAT ]] || ! is_integer "$AUTORELEASE_HEARTBEAT" || (( AUTORELEASE_HEARTBEAT > NOW + 3600 )); then
    title='Side B autorelease has not checked in: no valid heartbeat recorded'
    body="The AUTORELEASE_HEARTBEAT repository variable is missing, invalid or in the future (${AUTORELEASE_HEARTBEAT:-empty})."
    send_alert heartbeat high "$title" "$body" 21600
    return 0
  fi
  age=$((NOW - AUTORELEASE_HEARTBEAT))
  if (( age > 10800 )); then
    age_hours=$((age / 3600))
    title="Side B autorelease has not checked in for ${age_hours}h"
    body="The last Side B heartbeat was ${age_hours}h ago. Check whether the machine is offline, waiting at FileVault unlock, or the autorelease pipeline is broken."
    send_alert heartbeat high "$title" "$body" 21600
  fi
}

check_schedule_keepalive() {
  local age days
  is_integer "$LAST_COMMIT_TIME" || return 0
  age=$((NOW - LAST_COMMIT_TIME))
  if (( age > 50 * 86400 )); then
    days=$((age / 86400))
    send_alert schedule-keepalive high "Arc Alive watchdog schedule will be disabled soon" \
      "The default branch has had no commit for ${days} days. GitHub disables scheduled workflows in public repositories after 60 days without activity, which would silently stop this watchdog. Push a commit to main." 86400
  fi
}

main() {
  local chrome_file live_file chrome_line live_line
  local chrome_version chrome_milestone chrome_time
  local live_version live_status
  local chrome_ready=0 live_ready=0

  mkdir -p "$STATE_DIR"
  if ! is_integer "$NOW"; then
    printf 'NOW must be unix seconds\n' >&2
    exit 2
  fi
  if [[ $DRY_RUN != 1 && -z $NTFY_TOPIC ]]; then
    printf 'NTFY_TOPIC is required\n' >&2
    exit 2
  fi
  chrome_file=$STATE_DIR/chromiumdash-response.json
  live_file=$STATE_DIR/live-manifest-response.json

  if fetch_source chromiumdash "$CHROMIUMDASH_URL" "$FIXTURE_CHROMIUMDASH" "$chrome_file"; then
    if chrome_line=$(parse_chromiumdash "$chrome_file"); then
      IFS=$'\t' read -r chrome_version chrome_milestone chrome_time <<< "$chrome_line"
      if valid_version "$chrome_version" && is_integer "$chrome_milestone" && is_integer "$chrome_time"; then
        chrome_ready=1
        record_fetch_success chromiumdash
      else
        record_fetch_failure chromiumdash chromiumdash
      fi
    else
      record_fetch_failure chromiumdash chromiumdash
    fi
  else
    record_fetch_failure chromiumdash chromiumdash
  fi

  if fetch_source manifest "$LIVE_MANIFEST_URL" "$FIXTURE_LIVE_MANIFEST" "$live_file"; then
    if live_line=$(parse_live_manifest "$live_file"); then
      IFS=$'\t' read -r live_version live_status <<< "$live_line"
      if valid_version "$live_version" && [[ -n $live_status ]]; then
        live_ready=1
        record_fetch_success manifest
      else
        record_fetch_failure manifest 'live update manifest'
      fi
    else
      record_fetch_failure manifest 'live update manifest'
    fi
  else
    record_fetch_failure manifest 'live update manifest'
  fi

  rm -f "$chrome_file" "$live_file"

  if (( chrome_ready == 1 && live_ready == 1 )); then
    check_versions "$chrome_version" "$chrome_milestone" "$chrome_time" "$live_version" "$live_status"
  fi
  check_heartbeat
  check_schedule_keepalive

  if (( send_failures > 0 )); then
    exit 1
  fi
}

main "$@"
