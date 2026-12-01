#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  wait_for_no_build 7200
  ensure_vm_running
  trap stop_vm_if_started EXIT
  prepare_engine_test_stage
  run_vm_host_group soak_short
  echo "60 second launch smoke passed in $ARC_VM_HOST"
}

gate_finish main build
