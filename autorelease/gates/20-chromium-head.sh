#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local head version tree_version
  check_pipeline_owned_trees
  require_file "$ARC_CHROMIUM_SRC/chrome/VERSION" "release Chromium checkout has no chrome/VERSION: $ARC_CHROMIUM_SRC"
  head="$(git -C "$ARC_CHROMIUM_SRC" rev-parse HEAD)" || die "could not read Chromium HEAD"
  [ "$head" = "$(target_hash)" ] || die "Chromium HEAD $head does not match target hash $(target_hash)"
  version="$(target_version)"
  tree_version="$(sed -n 's/^MAJOR=//p;s/^MINOR=//p;s/^BUILD=//p;s/^PATCH=//p' "$ARC_CHROMIUM_SRC/chrome/VERSION" | paste -sd. -)"
  [ "$tree_version" = "$version" ] || die "chrome/VERSION is $tree_version, expected $version"
  python3 -B "$GATES_DIR/chromium_tree.py" --engine "$ARC_ENGINE_REPO" --chromium "$ARC_CHROMIUM_SRC"
  echo "Chromium $version at $head"
}

gate_finish main build
