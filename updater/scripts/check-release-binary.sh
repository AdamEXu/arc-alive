#!/bin/bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: $0 /path/to/arc-alive-update" >&2
  exit 2
fi
BINARY="$1"
if [ ! -f "$BINARY" ]; then
  echo "error: binary not found: $BINARY" >&2
  exit 2
fi

MATCHES="$(/usr/bin/strings "$BINARY" | grep -E -- '--allow-insecure-localhost|--test-skip-|--test-root-keys|--check-engine-script|--arc-binary|ARC_ALIVE_UPDATE_TEST_FAST' || true)"
if [ -n "$MATCHES" ]; then
  echo "error: test-build controls are present in $BINARY" >&2
  printf '%s\n' "$MATCHES" >&2
  exit 1
fi
