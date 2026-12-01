#!/usr/bin/env bash
set -euo pipefail

CHROMIUMDASH_URL=${CHROMIUMDASH_URL:-'https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Mac&num=1'}
LIVE_MANIFEST_URL=${LIVE_MANIFEST_URL:-'https://arc.axu.dev/update/v1/stable.json'}
STATE_DIR=${STATE_DIR:-${TMPDIR:-/tmp}/arc-alive-watchdog-state}
FIXTURE_MODE=${FIXTURE_MODE:-0}
FIXTURE_FETCH_FAILURES=${FIXTURE_FETCH_FAILURES:-}
FIXTURE_CHROMIUMDASH=${FIXTURE_CHROMIUMDASH:-}
FIXTURE_LIVE_MANIFEST=${FIXTURE_LIVE_MANIFEST:-}
DRY_RUN=${DRY_RUN:-0}
NTFY_TOPIC=${NTFY_TOPIC:-}
AUTORELEASE_HEARTBEAT=${AUTORELEASE_HEARTBEAT:-}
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
    .[0] as $r
    | if (($r.version | type) == "string" and ($r.milestone | type) == "number" and ($r.time | type) == "number") then
        [$r.version, ($r.milestone | floor | tostring), ($r.time | floor | tostring)] | @tsv
      else
        error("invalid chromiumdash release")
      end
  ' "$1"
}

parse_live_manifest() {
  jq -er '
    def current_engine:
      . as $p
      | ([ $p.engines[] | select(.serial == $p.release.engine) ][0] // $p.engines[0]);
    .payload
    | @base64d
    | fromjson
    | current_engine
    | if ((.name | type) == "string" and (.serial | type) == "number") then
        (.name | sub("-r[0-9]+$"; "")) as $chromium
        | [(.serial | tostring), .name, $chromium, ($chromium | split(".")[0])] | @tsv
      else
        error("invalid live engine")
      end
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

check_versions() {
  local chrome_version=$1 chrome_milestone=$2 chrome_time=$3 live_version=$4
  local live_milestone age_ms age_hours priority interval title body
  live_milestone=${live_version%%.*}
  if (( chrome_milestone > live_milestone )); then
    title="Chrome milestone $chrome_milestone is out; Arc needs a manual milestone update"
    body="Chrome Stable is milestone $chrome_milestone at $chrome_version, while Arc Alive is on $live_version."
    send_alert milestone high "$title" "$body" 86400
    return 0
  fi
  if (( chrome_milestone == live_milestone )) && version_lt "$live_version" "$chrome_version"; then
    age_ms=$((NOW * 1000 - chrome_time))
    age_hours=$((age_ms / 3600000))
    if (( age_ms > 43200000 )); then
      priority=high
      interval=21600
      if (( age_ms > 172800000 )); then
        priority=urgent
        interval=7200
      fi
      title="Arc Alive behind Chrome Stable: live $live_version, stable $chrome_version, for ${age_hours}h"
      body="Chrome Stable $chrome_version has been available for ${age_hours}h, while Arc Alive is on $live_version."
      send_alert behind "$priority" "$title" "$body" "$interval"
    fi
  fi
}

check_heartbeat() {
  local age age_hours title body
  if [[ -z $AUTORELEASE_HEARTBEAT ]] || ! is_integer "$AUTORELEASE_HEARTBEAT"; then
    title='Side B autorelease has not checked in: no heartbeat recorded'
    body='The AUTORELEASE_HEARTBEAT repository variable is missing or invalid.'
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

main() {
  local chrome_file live_file chrome_line live_line
  local chrome_version chrome_milestone chrome_time
  local live_serial live_name live_version live_milestone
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
      read -r chrome_version chrome_milestone chrome_time <<< "$chrome_line"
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
      read -r live_serial live_name live_version live_milestone <<< "$live_line"
      if valid_version "$live_version" && is_integer "$live_milestone"; then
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
    check_versions "$chrome_version" "$chrome_milestone" "$chrome_time" "$live_version"
  fi
  check_heartbeat

  if (( send_failures > 0 )); then
    exit 1
  fi
}

main "$@"
