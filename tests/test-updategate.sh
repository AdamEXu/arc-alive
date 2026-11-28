#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-updategate-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE"

python3 - "$ROOT/src/updategate.m" <<'PY'
import re, sys
source = open(sys.argv[1]).read()
calls = re.findall(r"CFUserNotification[A-Za-z]*\(", source)
assert calls == ["CFUserNotificationDisplayAlert("], calls
assert "kCFUserNotificationStopAlertLevel" in source
PY

"$ROOT/scripts/render-store-root.sh"
clang -fobjc-arc -fmodules -O2 -Wall -mmacosx-version-min=13.0 -I"$ROOT/build" \
  -o "$TMPBASE/updategate-harness" "$ROOT/tests/updategate-harness.m" -framework Foundation

FAKE_HELPER="$TMPBASE/fake-arc-alive-update"
cat > "$FAKE_HELPER" <<'EOF'
#!/bin/bash
set -u
command_name="${1:-}"
shift 2>/dev/null || true
all_args="$*"
store=""
user_state=""
previous=""
for arg in "$@"; do
  if [ "$previous" = "--store" ]; then store="$arg"; fi
  if [ "$previous" = "--user-state" ]; then user_state="$arg"; fi
  previous="$arg"
done
if [ -z "$store" ]; then exit 2; fi
if [ -n "$user_state" ] && [ -f "$user_state" ] && ! python3 - "$user_state" <<'PY'
import json, sys
announced = json.load(open(sys.argv[1])).get("announced") or {}
sys.exit(0 if isinstance(announced, dict) and all(isinstance(v, list) and all(isinstance(i, str) for i in v) for v in announced.values()) else 1)
PY
then
  printf '%s\n' "{\"schema\":1,\"command\":\"$command_name\",\"ok\":false,\"error\":\"corrupt update state: user-state.json\"}"
  exit 1
fi
{
  printf '%s' "$command_name"
  for arg in $all_args; do printf '\t%s' "$arg"; done
  printf '\n'
} >> "$store/helper-log"
mode="$(cat "$store/fake-mode" 2>/dev/null || echo normal)"
if [ -e /dev/fd/77 ]; then echo "leaked-fd $command_name" >> "$store/helper-log"; fi
state_file="$store/state.json"
write_probation() {
  cat > "$state_file" <<'JSON'
{"version":1,"phase":"probation","activation":{"id":"activation-test","from_generation":1,"to_generation":2,"from_engine_serial":1000,"to_engine_serial":2000,"from_runtime_serial":1,"to_runtime_serial":2,"release_id":"test-release-2","started_at":"2026-11-26T00:00:00Z","activated_at":"2026-11-26T00:00:01Z","launch_crashes":0}}
JSON
}
write_idle() {
  printf '%s\n' '{"version":1,"phase":"idle"}' > "$state_file"
}
switch_active() {
  ln -s "Generations/$1" "$store/.Active.test"
  rm "$store/Active"
  mv "$store/.Active.test" "$store/Active"
}
case "$command_name" in
  activate)
    if [ "$mode" = "activate-hang" ]; then
      ( sleep 30 ) &
      sleep 30
    fi
    if [ "$mode" = "activate-fail" ]; then
      printf '%s\n' '{"schema":1,"command":"activate","ok":false,"error":"failed"}'
      exit 1
    fi
    if [ "$mode" = "restore-resume" ]; then
      python3 - "$user_state" <<'PY'
import json, sys
path = sys.argv[1]
state = json.load(open(path))
state.pop("profile_restore", None)
json.dump(state, open(path, "w"))
PY
      switch_active 1
      write_idle
      printf '%s\n' '{"schema":1,"command":"activate","ok":true,"result":"rolled_back","state":"idle","generation":1,"from_generation":2,"to_generation":1,"release_id":"test-release-2"}'
      exit 0
    fi
    if [ "$mode" = "activate-garbage" ]; then
      head -c 300000 /dev/urandom
      exit 0
    fi
    phase="$(sed -n 's/.*"phase":"\([^"]*\)".*/\1/p' "$state_file" | head -n 1)"
    if [ "$phase" = "staged" ]; then
      switch_active 2
      write_probation
      printf '%s\n' '{"schema":1,"command":"activate","ok":true,"result":"activated","state":"probation","generation":2,"from_generation":1,"to_generation":2,"release_id":"test-release-2"}'
    elif [ "$phase" = "probation" ]; then
      printf '%s\n' '{"schema":1,"command":"activate","ok":true,"result":"activated","state":"probation","generation":2,"from_generation":1,"to_generation":2,"release_id":"test-release-2","reason":"recovered"}'
    else
      printf '%s\n' '{"schema":1,"command":"activate","ok":true,"result":"no_staged_update","state":"idle"}'
    fi
    ;;
  backup-profile)
    if [ "$mode" = "backup-busy" ]; then
      printf '%s\n' '{"schema":1,"command":"backup-profile","ok":false,"error":"another update process is running"}'
      exit 3
    fi
    if [ "$mode" = "backup-fail" ]; then
      printf '%s\n' '{"schema":1,"command":"backup-profile","ok":false,"error":"backup failed"}'
      exit 1
    fi
    printf '%s\n' '{"schema":1,"command":"backup-profile","ok":true,"result":"created","state":"probation","generation":2,"backup_path":"/tmp/profile-backup"}'
    ;;
  supervise)
    printf '%s\n' '{"schema":1,"command":"supervise","ok":true,"result":"already_supervised","state":"probation"}'
    ;;
  commit)
    write_idle
    printf '%s\n' '{"schema":1,"command":"commit","ok":true,"result":"committed","state":"idle","generation":2,"from_generation":1,"to_generation":2,"release_id":"test-release-2"}'
    ;;
  rollback)
    switch_active 1
    write_idle
    printf '%s\n' '{"schema":1,"command":"rollback","ok":true,"result":"rolled_back","state":"idle","generation":1,"from_generation":2,"to_generation":1,"release_id":"test-release-2"}'
    ;;
  relaunch)
    printf '%s\n' '{"schema":1,"command":"relaunch","ok":true,"result":"superseded","reason":"test"}'
    ;;
  check)
    printf '%s\n' '{"schema":1,"command":"check","ok":true,"result":"no_update","reason":"already_current"}'
    ;;
  *)
    printf '%s\n' '{"schema":1,"ok":false,"error":"unknown command"}'
    exit 2
    ;;
esac
EOF
chmod +x "$FAKE_HELPER"

generation_json() {
  serial="$1" runtime="$2" release_build="$3"
  cat <<EOF
{"version":1,"engine_serial":$serial,"engine_name":"engine-$serial","engine_chromium":"test","runtime_serial":$runtime,"runtime_version":"1.0","release_id":"test-release-$runtime","release_build":$release_build,"created_at":"2026-11-26T00:00:00Z"}
EOF
}

make_store() {
  store="$1" owner="$2" phase="$3"
  mkdir -p "$store/Generations/1" "$store/Generations/2" "$store/Runtimes/1/bin" "$store/Runtimes/2/bin" "$store/Engines.noindex/1000" "$store/Engines.noindex/2000" "$store/Staging"
  cat > "$store/store.json" <<EOF
{"format":1,"owner_uid":$owner,"install_id":"test-install","shell_format":2,"arc_build":91540}
EOF
  : > "$store/run.lock"
  generation_json 1000 1 1000 > "$store/Generations/1/generation.json"
  generation_json 2000 2 2000 > "$store/Generations/2/generation.json"
  ln -s ../../Runtimes/1 "$store/Generations/1/Runtime"
  ln -s ../../Runtimes/2 "$store/Generations/2/Runtime"
  ln -s ../../Engines.noindex/1000 "$store/Generations/1/ArcCore.framework"
  ln -s ../../Engines.noindex/2000 "$store/Generations/2/ArcCore.framework"
  cp "$FAKE_HELPER" "$store/Runtimes/1/bin/arc-alive-update"
  cp "$FAKE_HELPER" "$store/Runtimes/2/bin/arc-alive-update"
  chmod +x "$store/Runtimes/1/bin/arc-alive-update" "$store/Runtimes/2/bin/arc-alive-update"
  ln -s Generations/1 "$store/Active"
  case "$phase" in
    idle)
      printf '%s\n' '{"version":1,"phase":"idle"}' > "$store/state.json"
      ;;
    staged)
      printf '%s\n' '{"version":1,"phase":"staged","staged_generation":2,"staged_release_id":"test-release-2"}' > "$store/state.json"
      ;;
    probation)
      ln -sfn Generations/2 "$store/Active"
      cat > "$store/state.json" <<'EOF'
{"version":1,"phase":"probation","activation":{"id":"activation-test","from_generation":1,"to_generation":2,"from_engine_serial":1000,"to_engine_serial":2000,"from_runtime_serial":1,"to_runtime_serial":2,"release_id":"test-release-2","started_at":"2026-11-26T00:00:00Z","activated_at":"2026-11-26T00:00:01Z","launch_crashes":0}}
EOF
      ;;
  esac
  echo normal > "$store/fake-mode"
}

write_user_state() {
  file="$1" serial="$2"
  mkdir -p "$(dirname "$file")"
  cat > "$file" <<EOF
{"version":1,"last_engine_serial":$serial,"announced":{}}
EOF
}

run_harness() {
  mode="$1" store="$2" userstate="$3" report="$4"
  "$TMPBASE/updategate-harness" "$mode" "$store" "$userstate" "$report" >"$store/stdout.txt" 2>"$store/stderr.txt"
}

wait_for_log_count() {
  log="$1" count="$2"
  for _ in $(seq 1 100); do
    [ -f "$log" ] && [ "$(wc -l < "$log" | tr -d ' ')" -ge "$count" ] && return 0
    sleep 0.02
  done
  echo "timed out waiting for $log" >&2
  return 1
}


S="$TMPBASE/no-update"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" idle
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
report = json.loads((root / "report.json").read_text())["gate"]
assert report["owner"] is True
assert report["activate_result"] == "no_staged_update"
assert report["starting_generation"] == 1 and report["ending_generation"] == 1
assert "reexec" not in report
lines = (root / "store/helper-log").read_text().splitlines()
assert len(lines) == 1 and lines[0].startswith("activate\t"), lines
assert "\t--pid\t" in lines[0] and "\t--channel\t" in lines[0], lines
state = json.loads((root / "user-state.json").read_text())
assert "last_activation" not in state
PY

S="$TMPBASE/activation"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
wait_for_log_count "$S/store/helper-log" 3
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
report = json.loads((root / "report.json").read_text())["gate"]
assert report["activate_result"] == "activated"
assert report["backup_result"] == "created"
assert report["ending_generation"] == 2 and report["reexec"] is True
lines = (root / "store/helper-log").read_text().splitlines()
commands = [line.split("\t", 1)[0] for line in lines]
assert commands[:2] == ["activate", "backup-profile"], lines
assert "supervise" in commands, lines
state = json.loads((root / "user-state.json").read_text())
activation = state["last_activation"]
assert activation["release_id"] == "test-release-2"
assert activation["from_generation"] == 1 and activation["to_generation"] == 2
assert activation["trigger"] == "launch" and activation["announced"] is False
assert activation["build"] == 2000
assert "." not in activation["at"], activation
assert "clean_exit" not in state, state
PY

S="$TMPBASE/legacy-announced"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
cat > "$S/user-state.json" <<'EOF'
{"version":1,"last_engine_serial":1000,"clean_exit":true,"announced":{"rollback:2026-11-27T09:00:00Z":true}}
EOF
cp "$S/user-state.json" "$S/user-state.orig"
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
wait_for_log_count "$S/store/helper-log" 3
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
report = json.loads((root / "report.json").read_text())
assert report["notices"] == [], report
gate = report["gate"]
assert gate["activate_result"] == "activated" and gate["backup_result"] == "created", gate
assert gate["ending_generation"] == 2 and gate["reexec"] is True, gate
state = json.loads((root / "user-state.json").read_text())
assert state["announced"] == {"install_failed": ["rollback:2026-11-27T09:00:00Z"]}, state
assert state["last_engine_serial"] == 1000 and state["clean_exit"] is True, state
assert (root / "user-state.json.before-repair").read_bytes() == (root / "user-state.orig").read_bytes()
assert "user-state.json repaired (announced did not match" in (root / "store/stderr.txt").read_text()
PY

relaunch_user_state() {
  python3 - "$1" "$2" <<'PY'
import datetime, json, sys
at = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=int(sys.argv[2]))).strftime("%Y-%m-%dT%H:%M:%SZ")
json.dump({"version": 1, "last_engine_serial": 1000, "announced": {}, "relaunch_requested_at": at}, open(sys.argv[1], "w"))
PY
}

for case in nothing-activated:idle:5 activated:staged:5 old-request:idle:900; do
  name="${case%%:*}"; rest="${case#*:}"; phase="${rest%%:*}"; age="${rest#*:}"
  S="$TMPBASE/relaunch-$name"; mkdir -p "$S"
  make_store "$S/store" "$(id -u)" "$phase"
  relaunch_user_state "$S/user-state.json" "$age"
  run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
  python3 - "$S" "$name" <<'PY'
import json, pathlib, sys
root, name = pathlib.Path(sys.argv[1]), sys.argv[2]
document = json.loads((root / "report.json").read_text())
expected = ["softwareUpdaterWillRelaunchApp"] if name == "nothing-activated" else []
assert document["cleared_relaunch_keys"] == expected, (name, document)
PY
done
python3 - "$TMPBASE/no-update" <<'PY'
import json, pathlib, sys
assert json.loads((pathlib.Path(sys.argv[1]) / "report.json").read_text())["cleared_relaunch_keys"] == []
PY

S="$TMPBASE/rollback-then-good-activation"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
python3 - "$S/user-state.json" <<'PY'
import datetime, json, sys
now = datetime.datetime.now(datetime.timezone.utc)
rollback = (now - datetime.timedelta(seconds=120)).strftime("%Y-%m-%dT%H:%M:%SZ")
relaunch = (now - datetime.timedelta(seconds=2)).strftime("%Y-%m-%dT%H:%M:%SZ")
json.dump({
    "version": 1,
    "last_engine_serial": 1000,
    "announced": {"install_failed": ["rollback:" + rollback]},
    "relaunch_requested_at": relaunch,
    "pending_notice": {"kind": "rollback", "release_id": "test-release-1", "at": rollback},
}, open(sys.argv[1], "w"))
PY
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
assert document["gate"]["activate_result"] == "activated", document
assert document["cleared_relaunch_keys"] == [], document
PY

S="$TMPBASE/backup-failure"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
echo backup-busy > "$S/store/fake-mode"
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
report = document["gate"]
assert report["backup_rc"] == 3
assert report["rollback_result"] == "rolled_back"
assert report["reexec"] is True
lines = (root / "store/helper-log").read_text().splitlines()
commands = [line.split("\t", 1)[0] for line in lines]
assert commands.count("backup-profile") == 2, lines
assert commands[-1] == "rollback", lines
assert pathlib.Path(root / "store/Active").readlink().as_posix() == "Generations/1"
assert document["cleared_relaunch_keys"] == ["softwareUpdaterWillRelaunchApp"], document["cleared_relaunch_keys"]
PY

S="$TMPBASE/other-account"; mkdir -p "$S"
make_store "$S/store" 0 idle
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
report = json.loads((root / "report.json").read_text())["gate"]
assert report["owner"] is False
assert not (root / "store/helper-log").exists()
PY

S="$TMPBASE/reexec"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
write_user_state "$S/user-state.json" 1000
run_harness reexec "$S/store" "$S/user-state.json" "$S/report.json"
wait_for_log_count "$S/store/helper-log" 3
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
report = document["gate"]
assert report["reexec_skip"] is True
assert report["starting_generation"] == 2 and report["ending_generation"] == 2
assert document["run_lock_adopted"] is True
assert document["run_lock_cloexec"] is True
lines = (root / "store/helper-log").read_text().splitlines()
commands = [line.split("\t", 1)[0] for line in lines]
assert commands.count("activate") == 1, lines
assert commands.count("backup-profile") == 1, lines
assert commands.count("supervise") == 1, lines
state = json.loads((root / "user-state.json").read_text())
assert state["last_activation"]["to_generation"] == 2
PY

S="$TMPBASE/lifecycle"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" probation
write_user_state "$S/user-state.json" 2000
run_harness lifecycle "$S/store" "$S/user-state.json" "$S/report.json"
wait_for_log_count "$S/store/helper-log" 3
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
lines = (root / "store/helper-log").read_text().splitlines()
commands = [line.split("\t", 1)[0] for line in lines]
assert "supervise" in commands, lines
assert "commit" in commands, lines
state = json.loads((root / "user-state.json").read_text())
assert state["clean_exit"] is True
PY

S="$TMPBASE/automatic-check"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" idle
write_user_state "$S/user-state.json" 1000
KA_TEST_UPDATES_ENABLED=1 run_harness lifecycle "$S/store" "$S/user-state.json" "$S/report.json"
wait_for_log_count "$S/store/helper-log" 2
python3 - "$S" <<'PY'
import pathlib, sys
root = pathlib.Path(sys.argv[1])
lines = (root / "store/helper-log").read_text().splitlines()
checks = [line for line in lines if line.startswith("check\t")]
assert checks, lines
assert any("--kind\tautomatic" in line or "--kind automatic" in line for line in checks), checks
PY

S="$TMPBASE/profile-restore"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" idle
cat > "$S/user-state.json" <<'EOF'
{"version":1,"last_engine_serial":1000,"clean_exit":false,"announced":{},"profile_restore":{"backup_path":"/tmp/backup","profile_path":"/tmp/profile","temporary_path":"/tmp/temp","aside_path":"/tmp/aside","copy_complete":false,"current_moved_aside":false,"restored":false}}
EOF
set +e
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
status=$?
set -e
[ "$status" -eq 42 ] || { echo "profile-restore exit was $status" >&2; exit 1; }
[ "$(cut -f1 "$S/store/helper-log")" = "activate" ] || { echo "expected only activate before the restore stop" >&2; cat "$S/store/helper-log" >&2; exit 1; }

S="$TMPBASE/profile-restore-resumed"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" probation
echo restore-resume > "$S/store/fake-mode"
cat > "$S/user-state.json" <<'EOF'
{"version":1,"last_engine_serial":1000,"clean_exit":false,"announced":{},"profile_restore":{"backup_path":"/tmp/backup","profile_path":"/tmp/profile","temporary_path":"/tmp/temp","aside_path":"/tmp/aside","copy_complete":true,"current_moved_aside":true,"restored":false}}
EOF
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
report = document["gate"]
assert report["activate_result"] == "rolled_back", report
assert document["notices"] == [], document
assert report["reexec"] is True, report
assert document["cleared_relaunch_keys"], document
PY

S="$TMPBASE/backup-fails-outside-probation"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" idle
echo backup-fail > "$S/store/fake-mode"
write_user_state "$S/user-state.json" 999
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
report = document["gate"]
assert report["backup_rc"] == 1, report
assert "rollback_rc" not in report and "reexec" not in report, report
assert document["notices"] == [], document
commands = [line.split("\t", 1)[0] for line in (root / "store/helper-log").read_text().splitlines()]
assert "rollback" not in commands, commands
PY

S="$TMPBASE/rollback-with-previous-helper"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" probation
printf '#!/bin/bash\nkill -SEGV $$\n' > "$S/store/Runtimes/2/bin/arc-alive-update"
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
report = document["gate"]
assert report["backup_rc"] == -2, report
assert report["rollback_rc"] == 0 and report["rollback_result"] == "rolled_back", report
assert report["reexec"] is True and report["ending_generation"] == 1, report
assert document["notices"] == [], document
PY

S="$TMPBASE/supervisor-rollback-clears-relaunch"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" idle
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cat > "$S/user-state.json" <<EOF
{"version":1,"last_engine_serial":1000,"announced":{},"last_activation":{"release_id":"test-release-2","from_generation":1,"to_generation":2,"at":"$now","trigger":"relaunch","announced":false},"pending_notice":{"kind":"rollback","release_id":"test-release-2","at":"$now"}}
EOF
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
document = json.loads((pathlib.Path(sys.argv[1]) / "report.json").read_text())
assert document["cleared_relaunch_keys"], document
PY

S="$TMPBASE/unreadable-user-state"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" idle
printf '{"version":1,' > "$S/user-state.json"
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
[ -f "$S/user-state.json.unreadable" ] || { echo "unreadable user-state was not set aside" >&2; exit 1; }

S="$TMPBASE/helper-hangs"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
echo activate-hang > "$S/store/fake-mode"
write_user_state "$S/user-state.json" 1000
started=$(date +%s)
KA_TEST_HELPER_TIMEOUT=1 run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 10 ] || { echo "gate waited $elapsed s for a hung helper" >&2; exit 1; }
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
report = document["gate"]
assert report["activate_rc"] == -3, report
assert report["ending_generation"] == 1 and "reexec" not in report, report
assert document["notices"] == [] and "progress" not in document, document
PY

S="$TMPBASE/helper-garbage"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
echo activate-garbage > "$S/store/fake-mode"
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
report = document["gate"]
assert report["activate_rc"] == 0 and "activate_result" not in report, report
assert report["ending_generation"] == 1 and "reexec" not in report, report
assert document["notices"] == [] and "progress" not in document, document
PY

S="$TMPBASE/no-fd-leak"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" probation
write_user_state "$S/user-state.json" 2000
KA_TEST_LEAK_FD=1 KA_TEST_UPDATES_ENABLED=1 run_harness lifecycle "$S/store" "$S/user-state.json" "$S/report.json"
wait_for_log_count "$S/store/helper-log" 4
if grep -q leaked-fd "$S/store/helper-log"; then echo "helper inherited a descriptor" >&2; cat "$S/store/helper-log" >&2; exit 1; fi

S="$TMPBASE/helper-missing"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
rm "$S/store/Runtimes/1/bin/arc-alive-update" "$S/store/Runtimes/2/bin/arc-alive-update"
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
document = json.loads((root / "report.json").read_text())
report = document["gate"]
assert report["activate_rc"] == -1, report
assert document["notices"] == [], document
PY

S="$TMPBASE/helper-writable-by-others"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
chmod g+w "$S/store/Runtimes/1/bin"
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
report = json.loads((root / "report.json").read_text())["gate"]
assert report["owner"] is True and report["activate_rc"] == -1, report
assert not (root / "store/helper-log").exists()
PY

S="$TMPBASE/store-writable-by-others"; mkdir -p "$S"
make_store "$S/store" "$(id -u)" staged
chmod o+w "$S/store"
write_user_state "$S/user-state.json" 1000
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
python3 - "$S" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
report = json.loads((root / "report.json").read_text())["gate"]
assert report["owner"] is False, report
assert not (root / "store/helper-log").exists()
PY

S="$TMPBASE/run-lock-fifo"; mkdir -p "$S"
make_store "$S/store" 0 idle
rm "$S/store/run.lock"
mkfifo "$S/store/run.lock"
write_user_state "$S/user-state.json" 1000
started=$(date +%s)
run_harness run "$S/store" "$S/user-state.json" "$S/report.json"
[ $(( $(date +%s) - started )) -lt 10 ] || { echo "gate blocked on a FIFO run.lock" >&2; exit 1; }

echo "update gate tests passed"
