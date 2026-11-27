#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPDIR="${TMPDIR:-/tmp/arc-alive-update-tests}"
export TMPDIR
mkdir -p "$TMPDIR"
BEFORE="$TMPDIR/keychains-before.txt"
AFTER="$TMPDIR/keychains-after.txt"

security list-keychains -d user > "$BEFORE"
set +e
(
  cd "$ROOT"
  DEVELOPER_DIR=/Library/Developer/CommandLineTools swift test --build-path .build \
    -Xswiftc -DTESTING \
    -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
    -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks
)
STATUS=$?
set -e
security list-keychains -d user > "$AFTER"
if ! cmp -s "$BEFORE" "$AFTER"; then
  echo "error: user keychain search list changed during tests" >&2
  diff -u "$BEFORE" "$AFTER" >&2 || true
  exit 1
fi
exit "$STATUS"
