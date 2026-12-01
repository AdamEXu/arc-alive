#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local remote="/Volumes/Work/arc-alive-autorelease-gate" status
  wait_for_no_build 7200
  ensure_vm_running
  trap stop_vm_if_started EXIT
  prepare_engine_test_stage
  sync_engine_test_stage_vm
  set +e
  vm_ssh "security unlock-keychain -p admin login.keychain >/dev/null 2>&1; cd '$remote' && env HOST_TIMEOUT=180 tests/stock_profile/run.sh < /dev/null"
  status=$?
  set -e
  mkdir -p "$GATE_LOG_DIR/$GATE_NAME-vm"
  rsync -a -e "ssh -F '$(vm_ssh_config)' -o BatchMode=yes" \
    "$ARC_VM_HOST:$remote/out/host/run.log" "$GATE_LOG_DIR/$GATE_NAME-vm/stock-profile-run.log" >/dev/null 2>&1 || true
  [ "$status" -eq 0 ] || die "stock profile Safe Storage test failed in $ARC_VM_HOST with status $status"
  echo "Safe Storage protected values were readable in $ARC_VM_HOST"
}

gate_finish main build
