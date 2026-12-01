#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  wait_for_no_build 7200
  prepare_engine_test_stage
  trap vm_cleanup_clone EXIT
  vm_start_clone
  run_vm_host_group restore_load
  echo "a restored contents started loading, committed, ran script and became ready to display in a clone of $ARC_VM_BASE"
}

gate_finish main build
