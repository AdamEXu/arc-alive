#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=build-paths.sh
source "$ROOT/scripts/build-paths.sh"
ARC_ALIVE_BUILD_ROOT="$(arc_alive_build_root)"
export ARC_ALIVE_BUILD_ROOT
UPDATER_DEBUG_BUILD="$(arc_alive_build_path updater-debug)"
UPDATER_TEST_BUILD="$(arc_alive_build_path updater-debug-testing)"
UPDATER_RELEASE_BUILD="$(arc_alive_build_path updater-release)"
IMPORTER_TEST_BUILD="$(arc_alive_build_path importer-debug-testing)"
mkdir -p "$ARC_ALIVE_BUILD_ROOT"

echo "build cache: $ARC_ALIVE_BUILD_ROOT"
make -C "$ROOT" all
make -C "$ROOT" importer
swift_framework_flags=(
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks
  -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays
  -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks
)
DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build \
  --package-path "$ROOT/updater" --build-path "$UPDATER_DEBUG_BUILD"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build --build-tests \
  --package-path "$ROOT/updater" --build-path "$UPDATER_TEST_BUILD" \
  -Xswiftc -DTESTING "${swift_framework_flags[@]}"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build --build-tests \
  --package-path "$ROOT/importer" --build-path "$IMPORTER_TEST_BUILD" \
  -Xswiftc -DTESTING "${swift_framework_flags[@]}"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build -c release \
  --package-path "$ROOT/updater" --build-path "$UPDATER_RELEASE_BUILD" --product arc-alive-release

export ARC_ALIVE_SKIP_SWIFT_BUILD=1
"$ROOT/scripts/check-shell.sh"
"$ROOT/tests/test-config.sh"
"$ROOT/tests/test-autorelease-watchdog.sh"
(
  cd "$ROOT/updater"
  DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift test --skip-build --parallel \
    --build-path "$UPDATER_TEST_BUILD" \
    --filter '^ArcAliveUpdateCoreTests\.' --skip 'TreeHashTests' \
    -Xswiftc -DTESTING "${swift_framework_flags[@]}"
)
(
  cd "$ROOT/importer"
  DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift test --skip-build --parallel \
    --build-path "$IMPORTER_TEST_BUILD" \
    --filter '^ArcAliveImportTests\.' --skip 'EndToEndTests' \
    -Xswiftc -DTESTING "${swift_framework_flags[@]}"
)
python3 "$ROOT/tests/test-ci-verify.py"
echo "quick tests passed"
