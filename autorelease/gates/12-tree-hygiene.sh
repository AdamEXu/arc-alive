#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local upstream expected_upstream
  check_pipeline_owned_trees
  upstream="$(git -C "$ARC_ENGINE_REPO" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null)" || die "release engine branch has no upstream"
  expected_upstream="origin/chromium-$(target_milestone)-stable"
  [ "$upstream" = "$expected_upstream" ] || die "release engine upstream is $upstream, expected $expected_upstream"
  python3 -B "$GATES_DIR/chromium_tree.py" --engine "$ARC_ENGINE_REPO" --chromium "$ARC_CHROMIUM_SRC"
}

gate_finish main pre
