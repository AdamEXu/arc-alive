#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-config-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE"

python3 - "$ROOT" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
history = json.loads((root / "config.history.json").read_text())
current = json.loads((root / "config.default.json").read_text())
assert current in history, "config.default.json changed: append it to config.history.json"
PY

make -C "$ROOT" build/config_default.h build/config_history.h >/dev/null
clang -fobjc-arc -fmodules -O1 -Wall -mmacosx-version-min=13.0 -I"$ROOT/build" -I"$ROOT/src" \
  -o "$TMPBASE/config-harness" "$ROOT/tests/config-harness.m" "$ROOT/src/ka.m" -framework Foundation

run() {
  ARC_KEEPALIVE_CONFIG="$1" "$TMPBASE/config-harness" updates.ui updates.channel extraArguments services.sentry.redirect \
    services.firestore.hosts featureFlags.overrides keychain.mode version 2>/dev/null
}

python3 - "$ROOT" "$TMPBASE" <<'PY'
import copy, json, pathlib, sys
root, base = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
history = json.loads((root / "config.history.json").read_text())
oldest = history[0]
minimal = next(h for h in history if h.get("updates", {}).get("ui") == "minimal")
arc = next(h for h in history if h.get("updates", {}).get("ui") == "arc")
current = json.loads((root / "config.default.json").read_text())

edited = copy.deepcopy(oldest)
edited["services"]["sentry"]["redirect"] = "https://sentry.example.test/1"
edited["featureFlags"]["overrides"]["custom-flag"] = True
edited["extraArguments"] = ["--disable-software-updater", "--custom-switch"]
edited["mine"] = {"note": "kept"}
cases = {
    "edited-oldest": edited,
    "untouched-minimal": minimal,
    "untouched-arc": arc,
    "chose-arc": {"version": 2, "updates": {"ui": "arc"}},
    "sparse-v2": {"version": 2, "updates": {"ui": "minimal"}, "extraArguments": ["--disable-software-updater"]},
    "sparse-v1": {"version": 1, "updates": {"channel": "beta"}},
}
for name, document in cases.items():
    (base / f"{name}.json").write_text(json.dumps(document, indent=2))
(base / "target.json").write_text(json.dumps(minimal, indent=2))
(base / "linked.json").symlink_to(base / "target.json")
PY

cp "$TMPBASE/target.json" "$TMPBASE/target.orig"
for name in edited-oldest untouched-minimal untouched-arc chose-arc sparse-v2 sparse-v1 linked; do
  cp -P "$TMPBASE/$name.json" "$TMPBASE/$name.orig" 2>/dev/null || true
  run "$TMPBASE/$name.json" > "$TMPBASE/$name.first"
  cp "$TMPBASE/$name.json" "$TMPBASE/$name.after-first" 2>/dev/null || true
  run "$TMPBASE/$name.json" > "$TMPBASE/$name.second"
done

python3 - "$ROOT" "$TMPBASE" <<'PY'
import json, pathlib, sys
root, base = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
current = json.loads((root / "config.default.json").read_text())
default_ui = current["updates"]["ui"]

def report(name, run="first"):
    return json.loads((base / f"{name}.{run}").read_text())

def file(name):
    return json.loads((base / f"{name}.json").read_text())

r = report("edited-oldest")
assert r["updates.ui"] == default_ui, r
assert r["services.sentry.redirect"] == "https://sentry.example.test/1", r
assert r["services.firestore.hosts"] == current["services"]["firestore"]["hosts"], r
assert r["featureFlags.overrides"]["custom-flag"] is True and r["featureFlags.overrides"]["clear-firestore-when-remote-user-fails-to-fetch-enabled"] is False, r
assert r["featureFlags.overrides"]["arc-farewell-banner-enabled"] is False, r
assert current["featureFlags"]["overrides"]["arc-farewell-banner-enabled"] is False
assert r["extraArguments"] == ["--disable-software-updater", "--custom-switch"], r
assert r["keychain.mode"] == "real" and r["version"] == 2, r
assert "mine" in r["_keys"], r
assert file("edited-oldest") == {
    "version": 2,
    "extraArguments": ["--disable-software-updater", "--custom-switch"],
    "featureFlags": {"overrides": {"custom-flag": True}},
    "services": {"sentry": {"redirect": "https://sentry.example.test/1"}},
    "mine": {"note": "kept"},
}, file("edited-oldest")
assert (base / "edited-oldest.json.before-sparse").read_bytes() == (base / "edited-oldest.orig").read_bytes()

for name in ("untouched-minimal", "untouched-arc"):
    assert report(name)["updates.ui"] == default_ui, name
    assert file(name) == {"version": 2}, file(name)
assert report("chose-arc")["updates.ui"] == "arc"

for name in ("sparse-v2", "sparse-v1", "chose-arc"):
    assert (base / f"{name}.json").read_bytes() == (base / f"{name}.orig").read_bytes(), name
    assert not (base / f"{name}.json.before-sparse").exists(), name
assert report("sparse-v2")["updates.ui"] == "minimal"
assert report("sparse-v1")["updates.channel"] == "beta" and report("sparse-v1")["updates.ui"] == default_ui

assert (base / "linked.json").is_symlink() and not (base / "linked.json.before-sparse").exists()
assert (base / "target.json").read_bytes() == (base / "target.orig").read_bytes()
assert report("linked")["updates.ui"] == default_ui

for name in ("edited-oldest", "untouched-minimal", "untouched-arc", "chose-arc", "sparse-v2", "sparse-v1", "linked"):
    assert report(name, "first") == report(name, "second"), name
    if name != "linked":
        assert (base / f"{name}.json").read_bytes() == (base / f"{name}.after-first").read_bytes(), name
PY

echo "config tests passed"
