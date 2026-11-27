#!/bin/bash
set -euo pipefail
exec "$(cd "$(dirname "$0")" && pwd)/release-tool.sh" package runtime "$@"
