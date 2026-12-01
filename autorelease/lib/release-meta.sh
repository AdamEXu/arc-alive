#!/bin/bash

release_meta_epoch() {
  python3 - "${1:-}" <<'PY'
import sys, time
from datetime import datetime
value = sys.argv[1].strip()
if not value:
    print(int(time.time()))
    raise SystemExit
try:
    print(int(float(value)))
    raise SystemExit
except ValueError:
    pass
text = value.replace("Z", "+00:00")
try:
    print(int(datetime.fromisoformat(text).timestamp()))
except ValueError:
    print(f"invalid time: {value}", file=sys.stderr)
    raise SystemExit(1)
PY
}

release_meta_year_week() {
  python3 - "$1" <<'PY'
import sys
from datetime import datetime
value = datetime.fromtimestamp(int(sys.argv[1])).date()
week = (value.timetuple().tm_yday + 6) // 7
print(f"{value.year} {week:02d}")
PY
}

release_meta_local_ymd() {
  python3 - "$1" <<'PY'
import sys, time
print(time.strftime("%Y%m%d", time.localtime(int(sys.argv[1]))))
PY
}

release_meta_utc_ymd() {
  python3 - "$1" <<'PY'
import sys, time
print(time.strftime("%Y%m%d", time.gmtime(int(sys.argv[1]))))
PY
}

release_meta_next_engine_serial() {
  python3 - "$1" "${2:-0}" <<'PY'
import sys, time
epoch = int(sys.argv[1])
highest = int(sys.argv[2])
date_number = int(time.strftime("%Y%m%d", time.localtime(epoch)))
print(max(date_number * 100 + 1, highest + 1))
PY
}

release_meta_next_manifest_serial() {
  python3 - "$1" "${2:-0}" <<'PY'
import sys, time
epoch = int(sys.argv[1])
existing = int(sys.argv[2])
date_number = int(time.strftime("%Y%m%d", time.gmtime(epoch)))
automatic = 30000000000 + date_number * 100 + 1
print(max(automatic, existing + 1))
PY
}

release_meta_next_release_id() {
  local epoch="$1"
  shift || true
  python3 - "$epoch" "$@" <<'PY'
import sys
from datetime import datetime
epoch = int(sys.argv[1])
current = datetime.fromtimestamp(epoch).date()
year = current.year
week = (current.timetuple().tm_yday + 6) // 7
highest = -1
for value in sys.argv[2:]:
    parts = value.split(".")
    if len(parts) != 3 or not all(part.isdigit() for part in parts):
        continue
    if int(parts[0]) == year and int(parts[1]) == week:
        highest = max(highest, int(parts[2]))
print(f"{year}.{week:02d}.{highest + 1}")
PY
}

release_meta_next_release_sequence() {
  python3 - "$@" <<'PY'
import sys
builds = [int(value) for value in sys.argv[1:] if value.isdigit()]
if builds:
    print(max(builds) - 100000 + 1)
else:
    print(1)
PY
}

release_meta_build_for_sequence() {
  python3 - "$1" <<'PY'
import sys
print(100000 + int(sys.argv[1]))
PY
}

release_meta_next_engine_revision() {
  local scan_text
  scan_text="$(cat)"
  python3 - "$1" "$scan_text" <<'PY'
import re, sys
milestone = sys.argv[1]
text = sys.argv[2]
pattern = re.compile(r"(?<![0-9])" + re.escape(milestone) + r"(?:\.\d+){3}[- ]r([0-9]+)(?![0-9])")
highest = 0
for match in pattern.finditer(text):
    highest = max(highest, int(match.group(1)))
print(highest + 1)
PY
}

release_meta_engine_name() {
  printf '%s-r%s\n' "$1" "$2"
}
