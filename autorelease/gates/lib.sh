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
ARC_DEVELOPER_DIR="${ARC_DEVELOPER_DIR:-$ARC_T9/Xcode-26.3.app/Contents/Developer}"
ARC_PUBLISHED_REF="${ARC_PUBLISHED_REF:-origin/pages}"
ARC_VM_BASE="${ARC_VM_BASE:-alive-lab}"
ARC_VM_USER="${ARC_VM_USER:-admin}"
ARC_TEST_CA_DIR="${ARC_TEST_CA_DIR:-$ARC_T9/tart/alive-lab-test-ca}"
ARC_TART="${ARC_TART:-/opt/homebrew/bin/tart}"
ARC_OPENSSL="${ARC_OPENSSL:-/usr/bin/openssl}"
TART_HOME="${TART_HOME:-$ARC_T9/tart}"
ARC_SIGN_IDENTITY="${ARC_SIGN_IDENTITY:-Arc Alive Release Signing}"
VM_CLONE_PREFIX=arc-gate-
VM_SSH_ALIAS=arc-gate-vm
VM_REMOTE_STAGE=/Volumes/Work/arc-alive-autorelease-gate
export TART_HOME
export TART_NO_AUTO_PRUNE=1
export GIT_OPTIONAL_LOCKS=0
if [ -d "$ARC_DEVELOPER_DIR" ]; then
  export DEVELOPER_DIR="$ARC_DEVELOPER_DIR"
fi

gate_init() {
  GATE_NAME="$(basename "$0" .sh)"
  RUN_DIR="${1:?usage: $0 <run dir>}"
  RUN_DIR="$(cd "$RUN_DIR" 2>/dev/null && pwd)" || {
    echo "FAIL $GATE_NAME: run directory does not exist: ${1:-}" >&2
    exit 2
  }
  TARGET_JSON="$RUN_DIR/target.json"
  ENGINE_ASSET="$RUN_DIR/engine-asset.zip"
  GATE_LOG_DIR="$RUN_DIR/logs"
  GATE_STATE_DIR="$RUN_DIR/gates"
  GATE_LOG="$GATE_LOG_DIR/$GATE_NAME.log"
  GATE_WORK="$GATE_STATE_DIR/$GATE_NAME.work"
  mkdir -p "$GATE_LOG_DIR" "$GATE_STATE_DIR"
  rm -f "$GATE_STATE_DIR/$GATE_NAME.pass"
  rm -rf "$GATE_WORK" "$GATE_LOG_DIR/$GATE_NAME-vm"
  mkdir -p "$GATE_WORK"
  : > "$GATE_LOG"
  [ -f "$TARGET_JSON" ] || gate_abort 2 "target.json missing in $RUN_DIR"
}

gate_abort() {
  local rc="$1"
  shift
  echo "GATE-FAIL: $*" >> "$GATE_LOG"
  echo "FAIL $GATE_NAME: $*" >&2
  exit "$rc"
}

asset_build_id() {
  local recorded actual
  [ -f "$ENGINE_ASSET" ] || { echo "engine asset missing: $ENGINE_ASSET"; return 1; }
  [ -f "$RUN_DIR/build-id" ] || { echo "build-id missing in $RUN_DIR"; return 1; }
  recorded="$(tr -d '[:space:]' < "$RUN_DIR/build-id")"
  [[ "$recorded" =~ ^[0-9a-f]{64}$ ]] || { echo "build-id is not a SHA-256: ${recorded:-empty}"; return 1; }
  actual="$(sha256_file "$ENGINE_ASSET")"
  [ "$actual" = "$recorded" ] || { echo "engine asset SHA-256 $actual does not match build-id $recorded"; return 1; }
  printf '%s\n' "$recorded"
}

gate_finish() {
  local main_fn="$1" pass_mode="$2" rc reason pass_value check
  case "$pass_mode" in
    pre) pass_value=pre ;;
    build)
      check="$(asset_build_id)" || gate_abort 2 "$check"
      pass_value="$check"
      export GATE_BUILD_ID="$pass_value"
      ;;
    *) gate_abort 2 "unknown pass mode $pass_mode" ;;
  esac
  set +e
  (
    trap 'exit 143' TERM
    trap 'exit 130' INT
    trap 'exit 129' HUP
    set -euo pipefail
    "$main_fn"
  ) >>"$GATE_LOG" 2>&1 &
  GATE_MAIN_PID=$!
  trap 'kill -TERM "$GATE_MAIN_PID" 2>/dev/null' TERM INT HUP
  wait "$GATE_MAIN_PID"
  rc=$?
  while kill -0 "$GATE_MAIN_PID" 2>/dev/null; do
    wait "$GATE_MAIN_PID"
    rc=$?
  done
  trap - TERM INT HUP
  set -e
  if [ "${ARC_GATE_KEEP_WORK:-0}" != 1 ]; then
    rm -rf "$GATE_WORK"
  fi
  if [ "$rc" -eq 0 ]; then
    if [ "$pass_mode" = build ]; then
      check="$(asset_build_id)" || gate_abort 1 "after the gate ran: $check"
      [ "$check" = "$pass_value" ] || gate_abort 1 "engine asset changed while the gate ran ($pass_value, now $check)"
    fi
    printf '%s\n' "$pass_value" > "$GATE_STATE_DIR/.$GATE_NAME.pass.tmp"
    mv -f "$GATE_STATE_DIR/.$GATE_NAME.pass.tmp" "$GATE_STATE_DIR/$GATE_NAME.pass"
    exit 0
  fi
  reason="$(sed -n 's/^GATE-FAIL: //p' "$GATE_LOG" | tail -n 1)"
  [ -n "$reason" ] || reason="exited with status $rc; see $GATE_LOG"
  echo "FAIL $GATE_NAME: $reason" >&2
  exit "$rc"
}

die() {
  echo "GATE-FAIL: $*" >&2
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

published_file() {
  local path="$1" remote local_sha tries
  [ -n "${ARC_DIST_REPO:-}" ] || die "ARC_DIST_REPO is not set"
  local_sha="$(git -C "$ARC_DIST_REPO" rev-parse --verify --quiet "$ARC_PUBLISHED_REF^{commit}")" ||
    die "$ARC_PUBLISHED_REF is missing in $ARC_DIST_REPO"
  if [ -z "${PUBLISHED_REF_CONFIRMED:-}" ]; then
    remote=""
    for tries in 1 2 3; do
      remote="$(run_bounded 60 git -C "$ARC_DIST_REPO" ls-remote --exit-code "${ARC_PUBLISHED_REF%%/*}" "refs/heads/${ARC_PUBLISHED_REF#*/}" 2>/dev/null | awk '{print $1}')" && [ -n "$remote" ] && break
      remote=""
      [ "$tries" -lt 3 ] && sleep $((tries * 10))
    done
    [ -n "$remote" ] || die "could not read refs/heads/${ARC_PUBLISHED_REF#*/} from ${ARC_PUBLISHED_REF%%/*} to confirm the published state"
    [ "$remote" = "$local_sha" ] || die "$ARC_PUBLISHED_REF is $local_sha but the remote is at $remote; fetch before running gates"
    PUBLISHED_REF_CONFIRMED="$local_sha"
  fi
  git -C "$ARC_DIST_REPO" show "$PUBLISHED_REF_CONFIRMED:$path" || die "published $path missing at $ARC_PUBLISHED_REF"
}

decode_manifest_payload() {
  python3 - "$1" <<'PY'
import base64, json, sys
with open(sys.argv[1]) as f:
    envelope = json.load(f)
print(json.dumps(json.loads(base64.b64decode(envelope['payload'])), sort_keys=True))
PY
}

published_engine_field() {
  local manifest="$GATE_WORK/published-stable.json"
  [ -s "$manifest" ] || published_file update/v1/stable.json > "$manifest"
  decode_manifest_payload "$manifest" | python3 -c '
import json, sys
value = json.load(sys.stdin)["engines"][0]
for part in sys.argv[1].split("."):
    value = value[part]
print(value)' "$1"
}

gate_unpack_engine() {
  local entries
  [ -n "${GATE_BUILD_ID:-}" ] || die "gate_unpack_engine needs a build gate"
  BUILD_ID="$GATE_BUILD_ID"
  ENGINE_UNPACK_DIR="$GATE_WORK/engine"
  rm -rf "$ENGINE_UNPACK_DIR"
  mkdir -p "$ENGINE_UNPACK_DIR"
  ditto -x -k "$ENGINE_ASSET" "$ENGINE_UNPACK_DIR" || die "could not unpack engine-asset.zip"
  entries="$(ls -A "$ENGINE_UNPACK_DIR")"
  [ "$entries" = ArcCore.framework ] || die "engine asset must contain only ArcCore.framework at its root, found: $(printf '%s' "$entries" | tr '\n' ' ')"
  FRAMEWORK_DIR="$ENGINE_UNPACK_DIR/ArcCore.framework"
}

framework_tree_hash() {
  (cd "$1" && { find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | awk '{print $1}')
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

tart_cmd() {
  "$ARC_TART" "$@"
}

tart_vm_names() {
  local filter="$1"
  tart_cmd list --format json | python3 -c '
import json, sys
mode = sys.argv[1]
for vm in json.load(sys.stdin):
    if vm.get("Source") != "local":
        continue
    if mode == "running" and vm.get("State") != "running":
        continue
    print(vm["Name"])' "$filter"
}

vm_reap_stale_clones() {
  local name names
  names="$(tart_vm_names all)" || die "tart list failed"
  while IFS= read -r name; do
    case "$name" in
      "$VM_CLONE_PREFIX"*)
        echo "removing stale gate clone $name"
        tart_cmd stop "$name" --timeout 30 >/dev/null 2>&1 || true
        tart_cmd delete "$name" || die "could not delete stale gate clone $name"
        ;;
    esac
  done <<< "$names"
}

vm_wait_for_slot() {
  local waited=0 limit="$1" running
  while :; do
    running="$(tart_vm_names running)" || die "tart list failed"
    [ -n "$running" ] || return 0
    [ "$waited" -lt "$limit" ] || die "another VM is still running after ${limit}s: $(printf '%s' "$running" | tr '\n' ' ')"
    echo "waiting for running VMs to stop: $(printf '%s' "$running" | tr '\n' ' ')"
    sleep 30
    waited=$((waited + 30))
  done
}

write_vm_ssh_config() {
  ARC_VM_SSH_CONFIG="$GATE_WORK/ssh_config"
  {
    echo "Host $VM_SSH_ALIAS"
    echo "  HostName $1"
    echo "  User $ARC_VM_USER"
    echo "  BatchMode yes"
    echo "  StrictHostKeyChecking no"
    echo "  UserKnownHostsFile /dev/null"
    echo "  LogLevel ERROR"
    echo "  ConnectTimeout 15"
    echo "  ServerAliveInterval 15"
    echo "  ServerAliveCountMax 8"
    if [ -n "${ARC_VM_IDENTITY:-}" ]; then
      echo "  IdentityFile $ARC_VM_IDENTITY"
      echo "  IdentitiesOnly yes"
    fi
  } > "$ARC_VM_SSH_CONFIG"
  ARC_VM_HOST="$VM_SSH_ALIAS"
}

vm_start_clone() {
  local ip i
  [ -x "$ARC_TART" ] || die "tart not found at $ARC_TART"
  tart_cmd get "$ARC_VM_BASE" >/dev/null 2>&1 || die "base VM $ARC_VM_BASE does not exist in $TART_HOME"
  vm_reap_stale_clones
  vm_wait_for_slot "${ARC_VM_SLOT_WAIT:-7200}"
  VM_CLONE="$VM_CLONE_PREFIX$GATE_NAME-$(date -u +%Y%m%d%H%M%S)-$$"
  tart_cmd clone "$ARC_VM_BASE" "$VM_CLONE" || die "could not clone $ARC_VM_BASE to $VM_CLONE"
  if [ -n "${ARC_VM_MEMORY_MB:-}" ]; then
    tart_cmd set "$VM_CLONE" --memory "$ARC_VM_MEMORY_MB" || die "could not set clone memory to ${ARC_VM_MEMORY_MB} MB"
  fi
  tart_cmd run "$VM_CLONE" --no-graphics --no-audio >"$GATE_LOG_DIR/$GATE_NAME-tart.log" 2>&1 &
  VM_TART_PID=$!
  ip="$(tart_cmd ip "$VM_CLONE" --wait 300 2>/dev/null)" || die "clone $VM_CLONE got no IP address within 300s"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "tart ip returned an unexpected address: $ip"
  write_vm_ssh_config "$ip"
  for i in $(seq 1 $((${ARC_VM_SSH_WAIT:-300} / 5 + 1))); do
    kill -0 "$VM_TART_PID" 2>/dev/null || die "tart run exited while booting $VM_CLONE: $(tail -n 1 "$GATE_LOG_DIR/$GATE_NAME-tart.log" 2>/dev/null)"
    if vm_ssh true >/dev/null 2>&1; then
      echo "clone $VM_CLONE of $ARC_VM_BASE answers ssh at $ip"
      return 0
    fi
    sleep 5
  done
  die "clone $VM_CLONE did not answer ssh at $ip within ${ARC_VM_SSH_WAIT:-300}s"
}

vm_cleanup_clone() {
  local i
  [ -n "${VM_CLONE:-}" ] || return 0
  tart_cmd stop "$VM_CLONE" --timeout 60 >/dev/null 2>&1 || true
  if [ -n "${VM_TART_PID:-}" ]; then
    for i in $(seq 1 30); do
      kill -0 "$VM_TART_PID" 2>/dev/null || break
      sleep 2
    done
    kill -KILL "$VM_TART_PID" 2>/dev/null || true
    wait "$VM_TART_PID" 2>/dev/null || true
  fi
  for i in 1 2 3; do
    tart_cmd delete "$VM_CLONE" >/dev/null 2>&1 && break
    sleep 5
  done
  if tart_cmd get "$VM_CLONE" >/dev/null 2>&1; then
    echo "warning: clone $VM_CLONE could not be deleted; the next VM gate removes it"
  fi
  VM_CLONE=""
}

vm_ssh() {
  ssh -F "$ARC_VM_SSH_CONFIG" "$ARC_VM_HOST" "$@"
}

vm_scp() {
  scp -F "$ARC_VM_SSH_CONFIG" "$@"
}

vm_rsync() {
  rsync -e "ssh -F '$ARC_VM_SSH_CONFIG'" "$@"
}

prepare_engine_test_stage() {
  local stage="$GATE_WORK/stage"
  gate_unpack_engine
  require_dir "$ARC_DEVELOPER_DIR" "ARC_DEVELOPER_DIR does not exist: $ARC_DEVELOPER_DIR"
  ENGINE_TEST_STAGE="$stage"
  mkdir -p "$stage/tests" "$stage/out/host" "$stage/tools" "$stage/engine" "$stage/build"
  rsync -a --exclude results/ "$ARC_ENGINE_REPO/tests/host/" "$stage/tests/host/" || die "could not copy engine host tests"
  rsync -a "$ARC_ENGINE_REPO/tests/stock_profile/" "$stage/tests/stock_profile/" || die "could not copy engine stock profile tests"
  cp "$ARC_ENGINE_REPO/tools/make_stock_profile.py" "$stage/tools/" || die "could not copy make_stock_profile.py"
  rsync -a "$ARC_ENGINE_REPO/engine/" "$stage/engine/" || die "could not copy engine API headers and source"
  rsync -a "$ARC_ENGINE_REPO/chromium-patches/" "$stage/chromium-patches/" || die "could not copy chromium patches"
  cp "$ARC_CHROMIUM_SRC/out/OfficialPGO/args.gn" "$stage/build/args.gn" || die "could not copy official build args"
  mkdir -p "$stage/out/host/ArcAliveTestHost.app/Contents/MacOS" "$stage/out/host/ArcAliveTestHost.app/Contents/Frameworks"
  cp "$stage/tests/host/Info.plist" "$stage/out/host/ArcAliveTestHost.app/Contents/Info.plist"
  if ! DEVELOPER_DIR="$ARC_DEVELOPER_DIR" xcrun clang -fobjc-arc -fmodules -Wall -Werror -mmacosx-version-min=13.0 \
    -arch arm64 -I "$stage/engine/api" -F "$ENGINE_UNPACK_DIR" -framework ArcCore \
    -framework AppKit -framework CoreLocation \
    -o "$stage/out/host/ArcAliveTestHost.app/Contents/MacOS/ArcAliveTestHost" \
    "$stage/tests/host"/*.m; then
    die "could not build ArcAliveTestHost against the candidate framework"
  fi
  ditto "$FRAMEWORK_DIR" "$stage/out/host/ArcAliveTestHost.app/Contents/Frameworks/ArcCore.framework"
  codesign --force --sign - "$stage/out/host/ArcAliveTestHost.app" >/dev/null 2>&1 || die "could not ad-hoc sign ArcAliveTestHost"
  cat > "$stage/tests/host/pages/gate-smoke.html" <<'HTML'
<!doctype html><meta charset="utf-8"><title>Arc Alive Gate Smoke</title><h1>Arc Alive Gate Smoke</h1><script>window.gateSmoke = true</script>
HTML
  if ! python3 "$stage/tools/make_stock_profile.py" create "$stage/out/host/profile/User Data" \
    --password mock_password --extension-dir "$stage/tests/stock_profile/fixtures/unpacked"; then
    die "could not create the copied fixture profile"
  fi
}

sync_engine_test_stage_vm() {
  vm_ssh "mkdir -p '$VM_REMOTE_STAGE'" || die "could not create $VM_REMOTE_STAGE in the VM"
  vm_rsync -a --delete "$ENGINE_TEST_STAGE/" "$ARC_VM_HOST:$VM_REMOTE_STAGE/" || die "could not copy the test stage to the VM"
}

fetch_vm_log() {
  local remote_log="$1" local_log="$2"
  mkdir -p "$(dirname "$local_log")"
  vm_rsync -a "$ARC_VM_HOST:$remote_log" "$local_log" >/dev/null 2>&1 || return 1
  [ -s "$local_log" ]
}

verify_host_group_log() {
  local log="$1" group="$2" ok_count
  grep -q "scenario $group: start" "$log" || die "host log does not show scenario $group starting"
  grep -q "scenario $group: done" "$log" || die "host log does not show scenario $group finishing"
  grep -q "scenarios finished, 0 check(s) failed" "$log" || die "host log does not report 0 failed checks"
  ! grep -q "CHECK FAIL" "$log" || die "host log has a failed check: $(grep -m1 'CHECK FAIL' "$log")"
  ok_count="$(grep -c "CHECK ok" "$log" || true)"
  [ "${ok_count:-0}" -gt 0 ] || die "host log has no passing checks for $group"
  echo "$group: $ok_count host checks passed"
}

run_vm_host_group() {
  local group="$1" status local_log
  sync_engine_test_stage_vm
  set +e
  run_bounded 1800 vm_ssh "cd '$VM_REMOTE_STAGE' && env KEYCHAIN=mock HOST_TIMEOUT=180 tests/host/run.sh 'file://$VM_REMOTE_STAGE/tests/host/pages/gate-smoke.html' '$group' < /dev/null"
  status=$?
  set -e
  local_log="$GATE_LOG_DIR/$GATE_NAME-vm/$group-run.log"
  fetch_vm_log "$VM_REMOTE_STAGE/out/host/run.log" "$local_log" || die "could not copy the $group host log back from the VM"
  [ "$status" -eq 0 ] || die "host scenario $group failed in the VM with status $status"
  verify_host_group_log "$local_log" "$group"
}

check_test_ca() {
  local ca_cert="$ARC_TEST_CA_DIR/ca.pem" ca_key="$ARC_TEST_CA_DIR/ca.key" mode text
  [ -f "$ca_cert" ] && [ -f "$ca_key" ] || die "test CA missing: expected $ca_cert and $ca_key"
  mode="$(stat -f %Lp "$ca_key")"
  [ $((8#$mode & 8#077)) -eq 0 ] || die "test CA key $ca_key has mode $mode; it must not be readable by group or others"
  text="$("$ARC_OPENSSL" x509 -in "$ca_cert" -noout -text 2>/dev/null)" || die "test CA $ca_cert is not a readable certificate"
  grep -q 'CA:TRUE' <<< "$text" || die "test CA $ca_cert is not a CA certificate"
  "$ARC_OPENSSL" x509 -in "$ca_cert" -noout -checkend 86400 >/dev/null 2>&1 || die "test CA $ca_cert expires within a day"
  [ "$("$ARC_OPENSSL" x509 -in "$ca_cert" -noout -pubkey 2>/dev/null)" = "$("$ARC_OPENSSL" pkey -in "$ca_key" -pubout 2>/dev/null)" ] ||
    die "test CA key does not match $ca_cert"
}

mint_test_leaf() {
  local out="$1" san="$2" work start end
  check_test_ca
  work="$out/.ca-work"
  mkdir -p "$work"
  : > "$work/index.txt"
  "$ARC_OPENSSL" rand -hex 16 > "$work/serial"
  cat > "$work/ca.cnf" <<EOF
[ca]
default_ca = gate
[gate]
database = $work/index.txt
new_certs_dir = $work
serial = $work/serial
default_md = sha256
policy = gate_policy
unique_subject = no
copy_extensions = none
x509_extensions = gate_leaf
[gate_policy]
commonName = supplied
[gate_leaf]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = $san
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF
  start="$(date -u -v-1H +%y%m%d%H%M%SZ)"
  end="$(date -u -v+2d +%y%m%d%H%M%SZ)"
  (umask 077 && "$ARC_OPENSSL" ecparam -name prime256v1 -genkey -noout -out "$out/key.pem") >/dev/null 2>&1 || die "could not create the leaf key"
  "$ARC_OPENSSL" req -new -key "$out/key.pem" -subj '/CN=Arc Alive gate update server' -out "$work/leaf.csr" >/dev/null 2>&1 ||
    die "could not create the leaf certificate request"
  "$ARC_OPENSSL" ca -batch -notext -config "$work/ca.cnf" -cert "$ARC_TEST_CA_DIR/ca.pem" -keyfile "$ARC_TEST_CA_DIR/ca.key" \
    -in "$work/leaf.csr" -out "$out/cert.pem" -startdate "$start" -enddate "$end" >"$work/ca.log" 2>&1 ||
    die "could not sign the leaf certificate with the test CA: $(tail -n 1 "$work/ca.log")"
  "$ARC_OPENSSL" verify -CAfile "$ARC_TEST_CA_DIR/ca.pem" -purpose sslserver "$out/cert.pem" >/dev/null 2>&1 ||
    die "minted leaf certificate does not verify against the test CA"
  rm -rf "$work"
}

real_path() {
  python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

check_pipeline_owned_trees() {
  local engine_real chromium_real engine_env
  require_dir "$ARC_ENGINE_REPO" "release engine worktree missing: $ARC_ENGINE_REPO"
  require_dir "$ARC_CHROMIUM_SRC" "release Chromium checkout missing: $ARC_CHROMIUM_SRC"
  engine_real="$(real_path "$ARC_ENGINE_REPO")"
  chromium_real="$(real_path "$ARC_CHROMIUM_SRC")"
  [ "$engine_real" != "$(real_path "$ARC_T9/projects/arc-alive")" ] || die "ARC_ENGINE_REPO is the owner's live engine clone"
  [ "$chromium_real" != "$(real_path "$ARC_T9/chromium/src")" ] || die "ARC_CHROMIUM_SRC is the owner's live Chromium checkout"
  case "$chromium_real/" in
    "$(real_path "$ARC_T9/chromium")"/*) die "ARC_CHROMIUM_SRC is inside the owner's live Chromium checkout" ;;
  esac
  case "$engine_real/" in
    "$(real_path "$ARC_T9/projects/arc-alive")"/*) die "ARC_ENGINE_REPO is inside the owner's live engine clone" ;;
  esac
  engine_env="$ARC_ENGINE_REPO/scripts/env.local.sh"
  if [ -f "$engine_env" ] && grep -E '/Volumes/T9/projects/arc-alive([^-]|$)|/Volumes/T9/chromium/src([^/]|$)' "$engine_env" >/dev/null 2>&1; then
    die "$engine_env references the owner's live trees"
  fi
}

macho_sdk_version() {
  local out sdk
  out="$(xcrun otool -l "$1" 2>/dev/null)" || return 1
  sdk="$(awk '/LC_BUILD_VERSION/{found=1} found && $1 == "sdk" {print $2; exit}' <<< "$out")"
  [ -n "$sdk" ] || return 1
  printf '%s\n' "$sdk"
}
