#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib/common.sh
# shellcheck disable=SC1091
source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <low|default|high|urgent> <title> <message>" >&2
  exit 2
fi

level="$1"
title="$2"
message="$3"
case "$level" in
  low) priority=2 ;;
  default) priority=3 ;;
  high) priority=4 ;;
  urgent) priority=5 ;;
  *) echo "unknown priority: $level" >&2; exit 2 ;;
esac

title="$(printf '%s' "$title" | tr '\r\n' '  ' | head -c 180)"
message="${message:0:3500}"

if [[ "${ARC_NOTIFY_DRY_RUN:-0}" == 1 ]]; then
  printf '[dry-run] notify %s: %s\n%s\n' "$level" "$title" "$message"
  if [[ -n "${ARC_NOTIFY_LOG:-}" ]]; then
    printf '%s\t%s\t%s\n' "$level" "$title" "$(printf '%s' "$message" | tr '\n' ' ')" >> "$ARC_NOTIFY_LOG"
  fi
  exit 0
fi

if [[ -z "$ARC_NTFY_TOPIC" ]]; then
  echo "error: ARC_NTFY_TOPIC is not set" >&2
  exit 1
fi

printf '%s' "$message" | curl -fsS --max-time 20 \
  -H "Title: $title" \
  -H "Priority: $priority" \
  --data-binary @- \
  "https://ntfy.sh/$ARC_NTFY_TOPIC" >/dev/null
