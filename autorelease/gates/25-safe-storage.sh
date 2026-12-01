#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local status local_log
  wait_for_no_build 7200
  prepare_engine_test_stage
  trap vm_cleanup_clone EXIT
  vm_start_clone
  sync_engine_test_stage_vm
  set +e
  run_bounded 1800 vm_ssh "security unlock-keychain -p admin login.keychain >/dev/null 2>&1; cd '$VM_REMOTE_STAGE' && env HOST_TIMEOUT=180 tests/stock_profile/run.sh < /dev/null"
  status=$?
  set -e
  local_log="$GATE_LOG_DIR/$GATE_NAME-vm/stock-profile-run.log"
  fetch_vm_log "$VM_REMOTE_STAGE/out/stock-profile/run.log" "$local_log" || die "could not copy the stock profile host log back from the VM"
  [ "$status" -eq 0 ] || die "stock profile Safe Storage test failed in the VM with status $status"
  grep -q "CHECK ok" "$local_log" || die "stock profile host log has no passing checks"
  ! grep -q "CHECK FAIL" "$local_log" || die "stock profile host log has a failed check: $(grep -m1 'CHECK FAIL' "$local_log")"
  echo "Safe Storage protected values were readable in a clone of $ARC_VM_BASE"
}

gate_finish main build
