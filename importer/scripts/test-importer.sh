#!/bin/bash
# Unit tests plus the end-to-end sandbox run of arc-alive-import. Uses only a
# temporary keychain opened by explicit path, and fails if the user keychain
# search list changes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPDIR="${TMPDIR:-/tmp/arc-alive-import-tests}"
export TMPDIR
mkdir -p "$TMPDIR"
"$ROOT/scripts/build-sqlcipher.sh"

BEFORE="$(security list-keychains -d user)"
set +e
(
  cd "$ROOT"
  DEVELOPER_DIR=/Library/Developer/CommandLineTools swift build --build-path .build -Xswiftc -DTESTING --product arc-alive-import &&
  DEVELOPER_DIR=/Library/Developer/CommandLineTools swift test --build-path .build \
    -Xswiftc -DTESTING \
    -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
    -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks
)
STATUS=$?
set -e
AFTER="$(security list-keychains -d user)"
if [ "$BEFORE" != "$AFTER" ]; then
  echo "error: user keychain search list changed during tests" >&2
  diff <(printf '%s\n' "$BEFORE") <(printf '%s\n' "$AFTER") >&2 || true
  exit 1
fi
exit "$STATUS"
