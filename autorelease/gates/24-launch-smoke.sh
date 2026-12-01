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
  run_vm_host_group soak_short
  echo "60 second launch smoke passed in a clone of $ARC_VM_BASE"
}

gate_finish main build
