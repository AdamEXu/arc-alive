#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local count file kind expected requirement
  gate_unpack_engine
  expected="${ARC_SIGN_CERT_SHA1:-}"
  if [ -z "$expected" ]; then
    expected="$(published_engine_field asset.signer.cert_sha1)" || die "could not read the signer certificate from the published stable manifest"
  fi
  expected="$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')"
  [[ "$expected" =~ ^[0-9a-f]{40}$ ]] || die "expected signer certificate SHA-1 is malformed: $expected"
  requirement="certificate leaf = H\"$expected\""
  run_bounded 300 codesign --verify --deep --strict "-R=$requirement" "$FRAMEWORK_DIR" ||
    die "codesign --verify --deep --strict with leaf $expected failed for the framework"
  count=0
  while IFS= read -r -d '' file; do
    kind="$(file -b "$file")" || die "file(1) failed on $file"
    case "$kind" in
      *Mach-O*)
        count=$((count + 1))
        run_bounded 120 codesign --verify --strict "-R=$requirement" "$file" ||
          die "Mach-O file is not signed by certificate $expected: ${file#"$FRAMEWORK_DIR"/}"
        ;;
    esac
  done < <(find "$FRAMEWORK_DIR" -type f -print0)
  [ "$count" -gt 0 ] || die "no Mach-O files found in framework"
  echo "$count Mach-O files signed by certificate $expected ($ARC_SIGN_IDENTITY)"
}

gate_finish main build
