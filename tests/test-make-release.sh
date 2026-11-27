#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-make-release-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE"

make -C "$ROOT" build/ArcKeepAlive.dylib build/ArcKeepAlive-testing.dylib >/dev/null

make_runtime() {
  local dir="$1" dylib="$2"
  mkdir -p "$dir/bin"
  for file in apply.sh check-engine.sh signing-identity.sh config.default.json known-releases.txt pinned-release.txt store-root.txt; do
    cp "$ROOT/$file" "$dir/$file"
  done
  printf '{}\n' > "$dir/runtime.json"
  cp "$dylib" "$dir/ArcKeepAlive.dylib"
  for tool in arc-alive-update inject macho-scan keychain-grant app-swap arc-alive-import; do cp /usr/bin/true "$dir/bin/$tool"; done
  mkdir -p "$dir/licenses"
  printf 'license\n' > "$dir/licenses/SQLCipher-LICENSE.md"
}

seed_for() {
  python3 -I - "$1" "$2" <<'PY'
import base64, hashlib, json, os, sys
zip_path, out = sys.argv[1], sys.argv[2]
data = open(zip_path, "rb").read()
payload = {"release": {"runtime": 7}, "runtimes": [{"serial": 7, "asset": {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}}]}
json.dump({"payload": base64.b64encode(json.dumps(payload).encode()).decode()}, open(out, "w"))
PY
}

zip_dir() { (cd "$1" && zip -qry "$2" .); }

make_runtime "$TMPBASE/good" "$ROOT/build/ArcKeepAlive.dylib"
zip_dir "$TMPBASE/good" "$TMPBASE/good.zip"
seed_for "$TMPBASE/good.zip" "$TMPBASE/good-seed.json"

make_runtime "$TMPBASE/testing" "$ROOT/build/ArcKeepAlive-testing.dylib"
zip_dir "$TMPBASE/testing" "$TMPBASE/testing.zip"
seed_for "$TMPBASE/testing.zip" "$TMPBASE/testing-seed.json"

run() { SEED_MANIFEST="$1" RUNTIME_ZIP="$2" OUT="$TMPBASE/out.zip" STAGE_ONLY=1 "$ROOT/scripts/make-installer.sh" >"$TMPBASE/run.log" 2>&1; }

run "$TMPBASE/good-seed.json" "$TMPBASE/good.zip" || { cat "$TMPBASE/run.log" >&2; echo "matching runtime was refused" >&2; exit 1; }
if run "$TMPBASE/good-seed.json" "$TMPBASE/testing.zip"; then echo "runtime not named by the seed manifest was accepted" >&2; exit 1; fi
grep -q "is not runtime 7 of the seed manifest" "$TMPBASE/run.log" || { cat "$TMPBASE/run.log" >&2; exit 1; }
if run "$TMPBASE/testing-seed.json" "$TMPBASE/testing.zip"; then echo "runtime with a testing dylib was accepted" >&2; exit 1; fi
grep -q "test-build controls are present" "$TMPBASE/run.log" || { cat "$TMPBASE/run.log" >&2; exit 1; }
printf 'not json' > "$TMPBASE/bad-seed.json"
if run "$TMPBASE/bad-seed.json" "$TMPBASE/good.zip"; then echo "unreadable seed manifest was accepted" >&2; exit 1; fi

echo "make-release tests passed"
