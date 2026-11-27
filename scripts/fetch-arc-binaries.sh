#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
usage() { echo "usage: scripts/fetch-arc-binaries.sh --archive-dir DIR --output-dir DIR" >&2; exit 2; }
ARCHIVE="" OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --archive-dir) shift; ARCHIVE="${1:-}" ;;
    --output-dir) shift; OUT="${1:-}" ;;
    *) usage ;;
  esac
  shift
done
[ -n "$ARCHIVE" ] && [ -n "$OUT" ] || usage
mkdir -p "$OUT"
python3 -I - "$ROOT/known-releases.txt" "$ARCHIVE" "$OUT" <<'PY'
import hashlib, os, sys, zipfile
known, archive, out = sys.argv[1:]
failures=[]
for line in open(known):
    version, build, expected = line.split()
    zip_path=None
    for name in (f"Arc-{version}-{build}.zip", f"Arc-{version}.zip"):
        candidate=os.path.join(archive,name)
        if os.path.exists(candidate): zip_path=candidate; break
    target=os.path.join(out,f"Arc-{build}")
    if zip_path is None:
        failures.append(f"{build}: archived zip missing")
        continue
    try:
        with zipfile.ZipFile(zip_path) as zf:
            data=zf.read("Arc.app/Contents/MacOS/Arc")
    except Exception as error:
        failures.append(f"{build}: cannot read Arc.app/Contents/MacOS/Arc from {zip_path}: {error}")
        continue
    digest=hashlib.sha256(data).hexdigest()
    if digest != expected:
        failures.append(f"{build}: SHA-256 mismatch ({digest}, expected {expected})")
        continue
    with open(target,"wb") as handle: handle.write(data)
    os.chmod(target,0o755)
    print(f"verified {target}")
if failures:
    for failure in failures: print(f"error: {failure}", file=sys.stderr)
    sys.exit(1)
PY
