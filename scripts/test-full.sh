#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=build-paths.sh
source "$ROOT/scripts/build-paths.sh"
ARC_ALIVE_BUILD_ROOT="$(arc_alive_build_root)"
export ARC_ALIVE_BUILD_ROOT
UPDATER_TEST_BUILD="$(arc_alive_build_path updater-debug-testing)"
UPDATER_RELEASE_BUILD="$(arc_alive_build_path updater-release)"
IMPORTER_TEST_BUILD="$(arc_alive_build_path importer-debug-testing)"
mkdir -p "$ARC_ALIVE_BUILD_ROOT"
WORK="${TMPDIR:-/tmp}/arc-alive-full-test.$$"
mkdir -p "$WORK/logs" "$WORK/tmp"

# shellcheck disable=SC2329
cleanup() {
  status=$?
  if [ "$status" -eq 0 ]; then
    rm -rf "$WORK"
  else
    echo "test files kept at $WORK" >&2
  fi
}
trap cleanup EXIT

echo "build cache: $ARC_ALIVE_BUILD_ROOT"
make -C "$ROOT" all build/ArcKeepAlive-testing.dylib
make -C "$ROOT" importer
swift_framework_flags=(
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks
  -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
  -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks
)
DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build --build-tests \
  --package-path "$ROOT/updater" --build-path "$UPDATER_TEST_BUILD" \
  -Xswiftc -DTESTING "${swift_framework_flags[@]}"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build --build-tests \
  --package-path "$ROOT/importer" --build-path "$IMPORTER_TEST_BUILD" \
  -Xswiftc -DTESTING "${swift_framework_flags[@]}"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build -c release \
  --package-path "$ROOT/updater" --build-path "$UPDATER_RELEASE_BUILD" --product arc-alive-release

export ARC_ALIVE_SKIP_SWIFT_BUILD=1
unset ARC_ALIVE_UPDATE_TEST_ALLOW_KEYCHAIN_SEARCH_LIST
BEFORE_KEYCHAINS="$WORK/keychains-before"
AFTER_KEYCHAINS="$WORK/keychains-after"
security list-keychains -d user > "$BEFORE_KEYCHAINS"

suite_names=()
suite_pids=()
run_suite() {
  local name="$1"
  shift
  local tmp="$WORK/tmp/$name"
  mkdir -p "$tmp"
  (
    export TMPDIR="$tmp"
    "$@"
  ) > "$WORK/logs/$name.log" 2>&1 &
  suite_names+=("$name")
  suite_pids+=("$!")
}

run_suite shell-check "$ROOT/scripts/check-shell.sh"
for script in "$ROOT"/tests/*.sh; do
  name="$(basename "$script" .sh)"
  run_suite "$name" "$script"
done
run_suite test-ci-verify python3 "$ROOT/tests/test-ci-verify.py"
run_suite importer-suite "$ROOT/importer/scripts/test-importer.sh"
run_suite updater-suite "$ROOT/updater/scripts/test-updater.sh"

failures=0
for index in "${!suite_pids[@]}"; do
  name="${suite_names[$index]}"
  pid="${suite_pids[$index]}"
  if wait "$pid"; then
    echo "PASS $name"
  else
    status=$?
    echo "FAIL $name status=$status log=$WORK/logs/$name.log" >&2
    tail -80 "$WORK/logs/$name.log" >&2 || true
    failures=1
  fi
done

security list-keychains -d user > "$AFTER_KEYCHAINS"
if ! cmp -s "$BEFORE_KEYCHAINS" "$AFTER_KEYCHAINS"; then
  echo "error: user keychain search list changed during tests" >&2
  diff -u "$BEFORE_KEYCHAINS" "$AFTER_KEYCHAINS" >&2 || true
  failures=1
fi

if [ "$failures" -eq 0 ]; then
  echo "full tests passed"
fi
exit "$failures"
