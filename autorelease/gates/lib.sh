# shellcheck shell=bash
GATES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTORELEASE_DIR="$(cd "$GATES_DIR/.." && pwd)"

if [ -f "$AUTORELEASE_DIR/lib/common.sh" ]; then
  # shellcheck source=../lib/common.sh
  . "$AUTORELEASE_DIR/lib/common.sh"
elif [ -f "$HOME/.arc-autorelease/config.env" ]; then
  # shellcheck source=/dev/null
  . "$HOME/.arc-autorelease/config.env"
fi

ARC_T9="${ARC_T9:-/Volumes/T9}"
ARC_ENGINE_REPO="${ARC_ENGINE_REPO:-$ARC_T9/projects/arc-alive-release}"
ARC_CHROMIUM_SRC="${ARC_CHROMIUM_SRC:-$ARC_T9/chromium-release/src}"
ARC_STATE_DIR="${ARC_STATE_DIR:-$HOME/.arc-autorelease/state}"
ARC_VM_HOST="${ARC_VM_HOST:-alive-lab}"
TART_HOME="${TART_HOME:-$ARC_T9/tart}"
ARC_SIGN_IDENTITY="${ARC_SIGN_IDENTITY:-Arc Alive Release Signing}"
export TART_HOME

gate_init() {
  GATE_NAME="$(basename "$0" .sh)"
  RUN_DIR="${1:?usage: $0 <run dir>}"
  RUN_DIR="$(cd "$RUN_DIR" 2>/dev/null && pwd)" || {
    echo "FAIL $GATE_NAME: run directory does not exist: ${1:-}" >&2
    exit 2
  }
  TARGET_JSON="$RUN_DIR/target.json"
  GATE_LOG_DIR="$RUN_DIR/logs"
  GATE_STATE_DIR="$RUN_DIR/gates"
  GATE_LOG="$GATE_LOG_DIR/$GATE_NAME.log"
  mkdir -p "$GATE_LOG_DIR" "$GATE_STATE_DIR"
  [ -f "$TARGET_JSON" ] || {
    echo "FAIL $GATE_NAME: target.json missing in $RUN_DIR" >&2
    exit 2
  }
}

gate_finish() {
  local main_fn="$1" pass_mode="$2" rc reason pass_value
  set +e
  ( set -euo pipefail; "$main_fn" ) >>"$GATE_LOG" 2>&1
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    if [ "$pass_mode" = pre ]; then
      pass_value=pre
    else
      [ -f "$RUN_DIR/build-id" ] || {
        echo "FAIL $GATE_NAME: build-id missing in $RUN_DIR" >&2
        exit 2
      }
      pass_value="$(tr -d '[:space:]' < "$RUN_DIR/build-id")"
      [ -n "$pass_value" ] || {
        echo "FAIL $GATE_NAME: build-id is empty in $RUN_DIR" >&2
        exit 2
      }
    fi
    printf '%s\n' "$pass_value" > "$GATE_STATE_DIR/$GATE_NAME.pass"
    exit 0
  fi
  reason="$(sed -n 's/^GATE-FAIL: //p' "$GATE_LOG" | tail -n 1)"
  [ -n "$reason" ] || reason="exited with status $rc; see $GATE_LOG"
  echo "FAIL $GATE_NAME: $reason" >&2
  exit "$rc"
}

die() {
  echo "GATE-FAIL: $*"
  exit 1
}

require_file() { [ -f "$1" ] || die "$2"; }
require_dir() { [ -d "$1" ] || die "$2"; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "required command missing: $1"; }

json_field() {
  python3 - "$1" "$2" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    value = json.load(f)
for part in sys.argv[2].split('.'):
    if isinstance(value, list):
        value = value[int(part)]
    else:
        value = value[part]
print(value)
PY
}

target_field() { json_field "$TARGET_JSON" "$1"; }
target_version() { target_field version; }
target_milestone() { target_field milestone; }
target_hash() { target_field chromium_hash; }

sha256_file() { shasum -a 256 "$1" | awk '{print $1}'; }

run_bounded() {
  local seconds="$1" pid elapsed status
  shift
  "$@" &
  pid=$!
  elapsed=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$elapsed" -ge "$seconds" ]; then
      kill -TERM "$pid" 2>/dev/null || true
      sleep 2
      kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  wait "$pid"
  status=$?
  return "$status"
}

gate_verify_asset() {
  ENGINE_ASSET="$RUN_DIR/engine-asset.zip"
  [ -f "$ENGINE_ASSET" ] || die "engine asset missing: $ENGINE_ASSET"
  [ -f "$RUN_DIR/build-id" ] || die "build-id missing: $RUN_DIR/build-id"
  BUILD_ID="$(tr -d '[:space:]' < "$RUN_DIR/build-id")"
  ACTUAL_BUILD_ID="$(sha256_file "$ENGINE_ASSET")"
  [ "$ACTUAL_BUILD_ID" = "$BUILD_ID" ] || die "engine asset SHA-256 $ACTUAL_BUILD_ID does not match build-id $BUILD_ID"
}

gate_unpack_engine() {
  gate_verify_asset
  ENGINE_UNPACK_DIR="$GATE_STATE_DIR/engine-unpacked"
  local marker="$ENGINE_UNPACK_DIR/.build-id"
  if [ ! -d "$ENGINE_UNPACK_DIR/ArcCore.framework" ] || [ ! -f "$marker" ] || [ "$(cat "$marker" 2>/dev/null)" != "$BUILD_ID" ]; then
    rm -rf "$ENGINE_UNPACK_DIR.tmp" "$ENGINE_UNPACK_DIR"
    mkdir -p "$ENGINE_UNPACK_DIR.tmp"
    ditto -x -k "$ENGINE_ASSET" "$ENGINE_UNPACK_DIR.tmp" || die "could not unpack engine-asset.zip"
    [ -d "$ENGINE_UNPACK_DIR.tmp/ArcCore.framework" ] || die "engine asset has no ArcCore.framework at its root"
    printf '%s\n' "$BUILD_ID" > "$ENGINE_UNPACK_DIR.tmp/.build-id"
    mv "$ENGINE_UNPACK_DIR.tmp" "$ENGINE_UNPACK_DIR"
  fi
  FRAMEWORK_DIR="$ENGINE_UNPACK_DIR/ArcCore.framework"
}

framework_tree_hash() {
  (cd "$1" && { find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | awk '{print $1}')
}

vm_ssh_config() {
  local config="${ARC_VM_SSH_CONFIG:-$ARC_ENGINE_REPO/.local/vm/ssh_config}"
  [ -f "$config" ] || die "VM ssh config missing: $config"
  printf '%s\n' "$config"
}

vm_ssh() {
  ssh -F "$(vm_ssh_config)" -o BatchMode=yes "$ARC_VM_HOST" "$@"
}

vm_scp() {
  scp -F "$(vm_ssh_config)" -o BatchMode=yes "$@"
}

vm_rsync_ssh() {
  printf 'ssh -F %s -o BatchMode=yes' "$(vm_ssh_config)"
}

tart_cmd() {
  /opt/homebrew/bin/tart "$@"
}

wait_for_no_build() {
  local waited=0 limit="${1:-7200}"
  while pgrep -f '(^|/)(ninja|siso)([[:space:]]|$)' >/dev/null 2>&1; do
    [ "$waited" -lt "$limit" ] || die "a Chromium build is still running after ${limit}s"
    echo "waiting for ninja/siso build processes to finish"
    sleep 30
    waited=$((waited + 30))
  done
}

vm_state() {
  tart_cmd list 2>/dev/null | awk -v name="$ARC_VM_HOST" '$2 == name {print $NF; exit}'
}

ensure_vm_running() {
  VM_WAS_STARTED=0
  local state
  state="$(vm_state)"
  if [ "$state" != running ]; then
    tart_cmd run "$ARC_VM_HOST" --no-graphics --no-audio >"$GATE_LOG_DIR/$GATE_NAME-tart.log" 2>&1 &
    TART_PID=$!
    VM_WAS_STARTED=1
    echo "$TART_PID" > "$GATE_STATE_DIR/$GATE_NAME.tart.pid"
  fi
  local i
  for i in $(seq 1 90); do
    if vm_ssh true >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  die "VM $ARC_VM_HOST did not answer ssh"
}

stop_vm_if_started() {
  if [ "${VM_WAS_STARTED:-0}" = 1 ]; then
    tart_cmd stop "$ARC_VM_HOST" >/dev/null 2>&1 || true
    if [ -n "${TART_PID:-}" ]; then
      wait "$TART_PID" 2>/dev/null || true
    fi
  fi
}

decode_manifest_payload() {
  python3 - "$1" <<'PY'
import base64, json, sys
with open(sys.argv[1]) as f:
    envelope = json.load(f)
print(json.dumps(json.loads(base64.b64decode(envelope['payload'])), sort_keys=True))
PY
}

prepare_engine_test_stage() {
  gate_unpack_engine
  ENGINE_TEST_STAGE="$GATE_STATE_DIR/engine-test-stage"
  local marker="$ENGINE_TEST_STAGE/.test-stage-id"
  local stage_id engine_head
  engine_head="$(git -C "$ARC_ENGINE_REPO" rev-parse HEAD 2>/dev/null || echo unknown)"
  stage_id="v2:$BUILD_ID:$engine_head"
  if [ -f "$marker" ] && [ "$(cat "$marker")" = "$stage_id" ] && [ -x "$ENGINE_TEST_STAGE/out/host/ArcAliveTestHost.app/Contents/MacOS/ArcAliveTestHost" ]; then
    return 0
  fi
  rm -rf "$ENGINE_TEST_STAGE.tmp" "$ENGINE_TEST_STAGE"
  mkdir -p "$ENGINE_TEST_STAGE.tmp/tests" "$ENGINE_TEST_STAGE.tmp/out/host" "$ENGINE_TEST_STAGE.tmp/tools" "$ENGINE_TEST_STAGE.tmp/engine"
  rsync -a --exclude results/ "$ARC_ENGINE_REPO/tests/host/" "$ENGINE_TEST_STAGE.tmp/tests/host/" || die "could not copy engine host tests"
  rsync -a "$ARC_ENGINE_REPO/tests/stock_profile/" "$ENGINE_TEST_STAGE.tmp/tests/stock_profile/" || die "could not copy engine stock profile tests"
  cp "$ARC_ENGINE_REPO/tools/make_stock_profile.py" "$ENGINE_TEST_STAGE.tmp/tools/" || die "could not copy make_stock_profile.py"
  rsync -a "$ARC_ENGINE_REPO/engine/" "$ENGINE_TEST_STAGE.tmp/engine/" || die "could not copy engine API headers and source"
  rsync -a "$ARC_ENGINE_REPO/chromium-patches/" "$ENGINE_TEST_STAGE.tmp/chromium-patches/" || die "could not copy chromium patches"
  mkdir -p "$ENGINE_TEST_STAGE.tmp/build"
  cp "$ARC_CHROMIUM_SRC/out/OfficialPGO/args.gn" "$ENGINE_TEST_STAGE.tmp/build/args.gn" || die "could not copy official build args"
  mkdir -p "$ENGINE_TEST_STAGE.tmp/out/host/ArcAliveTestHost.app/Contents/MacOS" "$ENGINE_TEST_STAGE.tmp/out/host/ArcAliveTestHost.app/Contents/Frameworks"
  cp "$ENGINE_TEST_STAGE.tmp/tests/host/Info.plist" "$ENGINE_TEST_STAGE.tmp/out/host/ArcAliveTestHost.app/Contents/Info.plist"
  if ! DEVELOPER_DIR="${ARC_DEVELOPER_DIR:-}" xcrun clang -fobjc-arc -fmodules -Wall -Werror -mmacosx-version-min=13.0 \
    -arch arm64 -I "$ENGINE_TEST_STAGE.tmp/engine/api" -F "$ENGINE_UNPACK_DIR" -framework ArcCore \
    -framework AppKit -framework CoreLocation \
    -o "$ENGINE_TEST_STAGE.tmp/out/host/ArcAliveTestHost.app/Contents/MacOS/ArcAliveTestHost" \
    "$ENGINE_TEST_STAGE.tmp/tests/host"/*.m; then
    die "could not build ArcAliveTestHost against the candidate framework"
  fi
  ditto "$FRAMEWORK_DIR" "$ENGINE_TEST_STAGE.tmp/out/host/ArcAliveTestHost.app/Contents/Frameworks/ArcCore.framework"
  codesign --force --sign - "$ENGINE_TEST_STAGE.tmp/out/host/ArcAliveTestHost.app" >/dev/null 2>&1 || die "could not ad-hoc sign ArcAliveTestHost"
  cat > "$ENGINE_TEST_STAGE.tmp/tests/host/pages/gate-smoke.html" <<'HTML'
<!doctype html><meta charset="utf-8"><title>Arc Alive Gate Smoke</title><h1>Arc Alive Gate Smoke</h1><script>window.gateSmoke = true</script>
HTML
  mkdir -p "$ENGINE_TEST_STAGE.tmp/out/host/profile-fixture"
  if ! python3 "$ENGINE_TEST_STAGE.tmp/tools/make_stock_profile.py" create "$ENGINE_TEST_STAGE.tmp/out/host/profile-fixture/User Data" \
    --password mock_password --extension-dir "$ENGINE_TEST_STAGE.tmp/tests/stock_profile/fixtures/unpacked"; then
    die "could not create the copied fixture profile"
  fi
  printf '%s\n' "$stage_id" > "$ENGINE_TEST_STAGE.tmp/.test-stage-id"
  mv "$ENGINE_TEST_STAGE.tmp" "$ENGINE_TEST_STAGE"
}

reset_stage_profile() {
  rm -rf "$ENGINE_TEST_STAGE/out/host/profile"
  cp -R "$ENGINE_TEST_STAGE/out/host/profile-fixture" "$ENGINE_TEST_STAGE/out/host/profile"
}

sync_engine_test_stage_vm() {
  local config remote
  config="$(vm_ssh_config)"
  remote="/Volumes/Work/arc-alive-autorelease-gate"
  vm_ssh "mkdir -p '$remote'" || die "could not create remote test directory"
  rsync -a --delete -e "ssh -F '$config' -o BatchMode=yes" "$ENGINE_TEST_STAGE/" "$ARC_VM_HOST:$remote/" || die "could not copy the test stage to $ARC_VM_HOST"
}

run_vm_host_group() {
  local group="$1" remote="/Volumes/Work/arc-alive-autorelease-gate" status
  reset_stage_profile
  sync_engine_test_stage_vm
  set +e
  vm_ssh "cd '$remote' && env KEYCHAIN=mock HOST_TIMEOUT=180 tests/host/run.sh 'file://$remote/tests/host/pages/gate-smoke.html' '$group' < /dev/null"
  status=$?
  set -e
  mkdir -p "$GATE_LOG_DIR/$GATE_NAME-vm"
  rsync -a -e "ssh -F '$(vm_ssh_config)' -o BatchMode=yes" \
    "$ARC_VM_HOST:$remote/out/host/run.log" "$GATE_LOG_DIR/$GATE_NAME-vm/$group-run.log" >/dev/null 2>&1 || true
  [ "$status" -eq 0 ] || die "host scenario $group failed in $ARC_VM_HOST with status $status"
}
