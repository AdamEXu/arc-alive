#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
SWIFT_ARGS=(-c release --package-path "$ROOT/updater" --build-path "$ROOT/updater/.build")
swift build "${SWIFT_ARGS[@]}" --product arc-alive-release >&2
BIN="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)"
exec "$BIN/arc-alive-release" "$@"
