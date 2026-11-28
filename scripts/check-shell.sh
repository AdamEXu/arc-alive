#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

while IFS= read -r -d '' file; do
  bash -n "$file"
done < <(git ls-files -z --cached --others --exclude-standard '*.sh' '*.command' docs/install)

if command -v shellcheck >/dev/null 2>&1; then
  git ls-files -z --cached --others --exclude-standard '*.sh' '*.command' docs/install | xargs -0 shellcheck -x --exclude=SC1091,SC2012,SC2015,SC2034,SC2088
else
  echo "shellcheck not found; shellcheck checks skipped" >&2
fi
