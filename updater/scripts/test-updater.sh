#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT/.." && pwd)"
# shellcheck source=../../scripts/build-paths.sh
source "$REPO_ROOT/scripts/build-paths.sh"
TMPDIR="${TMPDIR:-/tmp/arc-alive-update-tests}"
export TMPDIR
mkdir -p "$TMPDIR"
BEFORE="$TMPDIR/keychains-before.$$"
AFTER="$TMPDIR/keychains-after.$$"
BUILD_PATH="${ARC_ALIVE_UPDATER_TEST_BUILD_PATH:-$(arc_alive_build_path updater-debug-testing)}"

security list-keychains -d user > "$BEFORE"
set +e
(
  cd "$ROOT"
  args=(test --build-path "$BUILD_PATH" --parallel)
  if [ "${ARC_ALIVE_SKIP_SWIFT_BUILD:-0}" = 1 ]; then args+=(--skip-build); fi
  DEVELOPER_DIR=/Library/Developer/CommandLineTools swift "${args[@]}" \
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
rm -f "$BEFORE" "$AFTER"
exit "$STATUS"
