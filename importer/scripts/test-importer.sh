#!/bin/bash
# Unit tests plus the end-to-end sandbox run of arc-alive-import. Uses only a
# temporary keychain opened by explicit path, and fails if the user keychain
# search list changes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT/.." && pwd)"
# shellcheck source=../../scripts/build-paths.sh
source "$REPO_ROOT/scripts/build-paths.sh"
TMPDIR="${TMPDIR:-/tmp/arc-alive-import-tests}"
export TMPDIR
mkdir -p "$TMPDIR"
"$ROOT/scripts/build-sqlcipher.sh"
BUILD_PATH="${ARC_ALIVE_IMPORTER_TEST_BUILD_PATH:-$(arc_alive_build_path importer-debug-testing)}"
RELEASE_BUILD_PATH="${ARC_ALIVE_IMPORTER_RELEASE_BUILD_PATH:-$(arc_alive_build_path importer-release)}"

BEFORE="$(security list-keychains -d user)"
set +e
(
  cd "$ROOT"
  if [ "${ARC_ALIVE_SKIP_SWIFT_BUILD:-0}" != 1 ]; then
    DEVELOPER_DIR=/Library/Developer/CommandLineTools swift build --build-path "$RELEASE_BUILD_PATH" -Xswiftc -DTESTING --product arc-alive-import
  fi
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
AFTER="$(security list-keychains -d user)"
if [ "$BEFORE" != "$AFTER" ]; then
  echo "error: user keychain search list changed during tests" >&2
  diff <(printf '%s\n' "$BEFORE") <(printf '%s\n' "$AFTER") >&2 || true
  exit 1
fi
exit "$STATUS"
