#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local count file authority bad
  gate_unpack_engine
  run_bounded 120 codesign --verify --deep --strict "$FRAMEWORK_DIR" || die "codesign --verify --deep --strict failed"
  count=0
  bad=""
  while IFS= read -r -d '' file; do
    if file -b "$file" | grep -q 'Mach-O'; then
      count=$((count + 1))
      authority="$(codesign -dvvv "$file" 2>&1 | sed -n 's/^Authority=//p' | head -n 1)"
      if [ "$authority" != "$ARC_SIGN_IDENTITY" ]; then
        bad="$file authority ${authority:-none}"
        break
      fi
    fi
  done < <(find "$FRAMEWORK_DIR" -type f -print0)
  [ -z "$bad" ] || die "signature identity mismatch: $bad"
  [ "$count" -gt 0 ] || die "no Mach-O files found in framework"
  echo "$count Mach-O files signed by $ARC_SIGN_IDENTITY"
}

gate_finish main build
