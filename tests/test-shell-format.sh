#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../scripts/build-paths.sh
source "$ROOT/scripts/build-paths.sh"
TMPBASE="${TMPDIR:-/tmp}/arc-alive-shell-test.$$"
trap 'if [ "$?" = 0 ]; then rm -rf "$TMPBASE"; else echo "test files kept at $TMPBASE" >&2; fi' EXIT
mkdir -p "$TMPBASE"

sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
tree_hash() {
  (cd "$1" && { find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' l; do echo "link $l -> $(readlink "$l")"; done
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | awk '{print $1}')
}
dir_size() { find "$1" -type f -print0 | xargs -0 stat -f %z 2>/dev/null | awk '{s += $1} END {print s + 0}'; }
cdhash() { codesign -dv --verbose=4 "$1" 2>&1 | sed -n 's/^CDHash=//p' | head -n 1; }

make -C "$ROOT" >/dev/null
UPDATER_DEBUG_BUILD_PATH="${ARC_ALIVE_UPDATER_TEST_BUILD_PATH:-$(arc_alive_build_path updater-debug-testing)}"
if [ "${ARC_ALIVE_SKIP_SWIFT_BUILD:-0}" != 1 ]; then
  DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build \
    --package-path "$ROOT/updater" --build-path "$UPDATER_DEBUG_BUILD_PATH" \
    -Xswiftc -DTESTING \
    -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
    -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks >/dev/null
fi
UPDATER_BIN_DIR="$(DEVELOPER_DIR="${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" swift build \
  --package-path "$ROOT/updater" --build-path "$UPDATER_DEBUG_BUILD_PATH" --show-bin-path)"

WORK="$TMPBASE/work"
PKG="$TMPBASE/Arc Alive Installer"
PAYLOAD="$PKG/Payload"
APPS="$TMPBASE/Applications"
FAKEHOME="$TMPBASE/home"
STORE="$TMPBASE/store"
DEST="$APPS/Arc.app"
mkdir -p "$WORK" "$PAYLOAD/bin" "$APPS" "$FAKEHOME"

VERSION=1.178.2
BUILD=93916
OLDER_VERSION=1.174.3
OLDER_BUILD=91540
MIDDLE_VERSION=1.176.1
MIDDLE_BUILD=92241
KEPT_VERSION=1.179.0
KEPT_BUILD=94000
OFFICIAL="$WORK/official/Arc.app"
mkdir -p "$OFFICIAL/Contents/MacOS" "$OFFICIAL/Contents/Frameworks/ArcCore.framework/Versions/A/Resources" "$OFFICIAL/Contents/Resources"
cat > "$WORK/ArcMain.c" <<'EOF'
int main(void) { return 0; }
EOF
clang -Wl,-headerpad_max_install_names -o "$OFFICIAL/Contents/MacOS/Arc" "$WORK/ArcMain.c"
cat > "$WORK/CoreMain.c" <<'EOF'
int ArcFakeCoreAnswer(void) { return 42; }
EOF
clang -dynamiclib -o "$OFFICIAL/Contents/Frameworks/ArcCore.framework/Versions/A/ArcCore" "$WORK/CoreMain.c"
ln -s A "$OFFICIAL/Contents/Frameworks/ArcCore.framework/Versions/Current"
ln -s Versions/Current/ArcCore "$OFFICIAL/Contents/Frameworks/ArcCore.framework/ArcCore"
ln -s Versions/Current/Resources "$OFFICIAL/Contents/Frameworks/ArcCore.framework/Resources"
cat > "$OFFICIAL/Contents/Frameworks/ArcCore.framework/Versions/A/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>company.thebrowser.browser.framework</string>
<key>CFBundleExecutable</key><string>ArcCore</string>
<key>CFBundleShortVersionString</key><string>159.0.8154.34</string>
<key>ArcAliveExternalFramework</key><true/>
</dict></plist>
EOF
cat > "$OFFICIAL/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>company.thebrowser.Browser</string>
<key>CFBundleExecutable</key><string>Arc</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
</dict></plist>
EOF
chmod +x "$OFFICIAL/Contents/MacOS/Arc"
EXEC_SHA="$(sha256 "$OFFICIAL/Contents/MacOS/Arc")"
PINZIP="$WORK/Arc.zip"
(cd "$(dirname "$OFFICIAL")" && ditto -c -k --keepParent Arc.app "$PINZIP")
ZIP_SHA="$(sha256 "$PINZIP")"
ZIP_SIZE="$(stat -f %z "$PINZIP")"

cp "$ROOT/installer/Install Arc Alive.command" "$ROOT/installer/Uninstall Arc Alive.command" "$PKG/"
mkdir -p "$PKG/.installer"
cp "$ROOT/installer/common.sh" "$PKG/.installer/"
cp "$ROOT/apply.sh" "$ROOT/store-root.txt" "$ROOT/check-engine.sh" "$ROOT/signing-identity.sh" "$ROOT/config.default.json" "$ROOT/pinned-release.txt" "$PAYLOAD/"
cp "$ROOT/build/ArcKeepAlive.dylib" "$PAYLOAD/"
cp "$ROOT/build/inject" "$ROOT/build/macho-scan" "$ROOT/build/keychain-grant" "$ROOT/build/app-swap" "$PAYLOAD/bin/"
cp "$UPDATER_BIN_DIR/arc-alive-update" "$PAYLOAD/bin/"
# Stands in for arc-alive-import (tested on its own by importer/scripts/test-importer.sh):
# records its arguments and exits with the status the scenario asks for.
cat > "$PAYLOAD/bin/arc-alive-import" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/import-calls.txt"
echo "If macOS asks for your password, it is to read Dia's saved logins: enter it and choose Allow."
exit "$(cat "$HOME/import-status" 2>/dev/null || echo 0)"
EOF
chmod +x "$PKG/"*.command "$PAYLOAD/apply.sh" "$PAYLOAD/check-engine.sh" "$PAYLOAD/signing-identity.sh" "$PAYLOAD/bin/"*
printf '%s\n' "$OLDER_VERSION $OLDER_BUILD $EXEC_SHA" "$MIDDLE_VERSION $MIDDLE_BUILD $EXEC_SHA" "$VERSION $BUILD $EXEC_SHA" "$KEPT_VERSION $KEPT_BUILD $EXEC_SHA" > "$PAYLOAD/known-releases.txt"
cat > "$PAYLOAD/pinned-release.txt" <<EOF
version $VERSION
build $BUILD
zip-sha256 $ZIP_SHA
executable-sha256 $EXEC_SHA
url file://$PINZIP
zip-size $ZIP_SIZE
EOF
cat > "$PAYLOAD/runtime.json" <<'EOF'
{"serial":14,"version":"1.4.0"}
EOF

ENGINE_PAYLOAD="$WORK/engine/ArcCore.framework"
mkdir -p "$ENGINE_PAYLOAD/Versions/A/Resources"
cp "$OFFICIAL/Contents/Frameworks/ArcCore.framework/Versions/A/Resources/Info.plist" "$ENGINE_PAYLOAD/Versions/A/Resources/Info.plist"
cp "$OFFICIAL/Contents/Frameworks/ArcCore.framework/Versions/A/ArcCore" "$ENGINE_PAYLOAD/Versions/A/ArcCore"
mkdir -p "$ENGINE_PAYLOAD/Versions/A/Resources/licenses"
printf 'engine license\n' > "$ENGINE_PAYLOAD/Versions/A/Resources/licenses/LICENSE"
printf 'engine notice\n' > "$ENGINE_PAYLOAD/Versions/A/Resources/licenses/NOTICE"
printf 'chromium license\n' > "$ENGINE_PAYLOAD/Versions/A/Resources/licenses/LICENSE.chromium"
printf '<html><body>generated credits</body></html>\n' > "$ENGINE_PAYLOAD/Versions/A/Resources/licenses/about_credits.html"
ln -s A "$ENGINE_PAYLOAD/Versions/Current"
ln -s Versions/Current/ArcCore "$ENGINE_PAYLOAD/ArcCore"
ln -s Versions/Current/Resources "$ENGINE_PAYLOAD/Resources"
HELPER_APP="$ENGINE_PAYLOAD/Versions/A/Helpers/Arc Helper.app"
mkdir -p "$HELPER_APP/Contents/MacOS"
cp "$OFFICIAL/Contents/MacOS/Arc" "$HELPER_APP/Contents/MacOS/Arc Helper"
cat > "$HELPER_APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>company.thebrowser.browser.helper</string>
<key>CFBundleExecutable</key><string>Arc Helper</string>
</dict></plist>
EOF
ENGINE_ZIP="$WORK/engine.zip"
(cd "$WORK/engine" && ditto -c -k ArcCore.framework "$ENGINE_ZIP")
ENGINE_SIZE="$(stat -f %z "$ENGINE_ZIP")"
ENGINE_SHA="$(sha256 "$ENGINE_ZIP")"
ENGINE_TREE="$(tree_hash "$ENGINE_PAYLOAD")"
ENGINE_UNPACKED="$(dir_size "$ENGINE_PAYLOAD")"
RUNTIME_TREE="$(tree_hash "$PAYLOAD")"
RUNTIME_UNPACKED="$(dir_size "$PAYLOAD")"

cp "$ROOT/updater/Tests/ArcAliveUpdaterTests/Fixtures/test-only-ed25519-keys.json" "$WORK/test-keys.json"
mkdir -p "$WORK/live"
python3 - "$WORK/test-keys.json" "$PKG/.installer/seed-manifest.json" "$WORK/live/stable.json" "$ENGINE_ZIP" "$ENGINE_SIZE" "$ENGINE_SHA" "$ENGINE_UNPACKED" "$ENGINE_TREE" "$RUNTIME_UNPACKED" "$RUNTIME_TREE" <<'PY'
import base64, hashlib, json, pathlib, sys
from datetime import datetime, timedelta, timezone
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

keys_file, output, live_output, engine_zip, engine_size, engine_sha, engine_unpacked, engine_tree, runtime_unpacked, runtime_tree = sys.argv[1:]
keys = json.load(open(keys_file))["keys"]
def raw(name):
    return base64.b64decode(keys[name]["private"])
def public(name):
    return base64.b64decode(keys[name]["public"])
def canon(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
def stamp(delta):
    return (datetime.now(timezone.utc) + delta).strftime("%Y-%m-%dT%H:%M:%SZ")
release_private = Ed25519PrivateKey.from_private_bytes(raw("release"))
root_private = Ed25519PrivateKey.from_private_bytes(raw("root1"))
release_public = public("release")
keyid = hashlib.sha256(release_public).digest()[:4].hex()
delegation = {
    "version": 1,
    "issued": stamp(timedelta(hours=-1)),
    "expires": stamp(timedelta(days=90)),
    "release_keys": [{"keyid": keyid, "ed25519": keys["release"]["public"]}],
    "revoked": []
}
asset = {
    "urls": [pathlib.Path(engine_zip).absolute().as_uri()],
    "format": "zip",
    "size": int(engine_size),
    "sha256": engine_sha,
    "unpacked_size": int(engine_unpacked),
    "tree_sha256": engine_tree,
    "signer": {"kind": "self-signed", "cert_sha1": "0" * 40}
}
runtime_asset = dict(asset)
runtime_asset.update({
    "urls": ["https://example.invalid/runtime.zip"],
    "size": 1,
    "sha256": "0" * 64,
    "unpacked_size": int(runtime_unpacked),
    "tree_sha256": runtime_tree
})
manifest = {
    "schema": 1,
    "channel": "stable",
    "serial": 2026112602,
    "issued": stamp(timedelta(hours=-1)),
    "expires": stamp(timedelta(days=60)),
    "manifest_urls": ["https://example.invalid/stable.json"],
    "info_url": "https://example.invalid/info",
    "installer_url": "https://example.invalid/installer",
    "release": {
        "id": "test-2026112602",
        "build": 2026112601,
        "title": "Arc Alive test",
        "notes_html": "<p>Test notes</p>",
        "notes_url": "https://example.invalid/notes",
        "engine": 2026112601,
        "runtime": 14,
        "rollout_percent": 100,
        "critical": False
    },
    "engines": [{
        "serial": 2026112601,
        "name": "159.0.8154.34-r2",
        "chromium": "159.0.8154.34",
        "arch": ["arm64"] if pathlib.Path('/opt/homebrew').exists() else ["x86_64"],
        "min_macos": "12.0",
        "requires": {"runtime_min": 1, "shell_formats": [2], "arc_builds": [91540, 92241, 93916, 94000]},
        "same_profile_as": [1000],
        "asset": asset
    }],
    "runtimes": [{
        "serial": 14,
        "version": "1.4.0",
        "requires": {"shell_formats": [2]},
        "asset": runtime_asset
    }],
    "holds": [],
    "rollback": None
}
def envelope(manifest):
    delegation_data = canon(delegation)
    payload_data = canon(manifest)
    return canon({
        "arc_alive_update": 1,
        "delegation": {
            "payload": base64.b64encode(delegation_data).decode(),
            "sig": base64.b64encode(root_private.sign(delegation_data)).decode()
        },
        "payload": base64.b64encode(payload_data).decode(),
        "signatures": [{"keyid": keyid, "sig": base64.b64encode(release_private.sign(payload_data)).decode()}]
    })
pathlib.Path(output).write_bytes(envelope(manifest))
live = json.loads(json.dumps(manifest))
live["serial"] = 2026112603
live["release"]["id"] = "test-2026112603"
live["release"]["runtime"] = 15
bad_runtime = dict(asset)
bad_runtime["sha256"] = "0" * 64
live["runtimes"] = [{"serial": 15, "version": "1.5.0", "requires": {"shell_formats": [2]}, "asset": bad_runtime}]
pathlib.Path(live_output).write_bytes(envelope(live))
PY

export HOME="$FAKEHOME"
export TMPDIR="$TMPBASE/tmp"
mkdir -p "$TMPDIR"
export ARC_ALIVE_DEST="$DEST"
export KEEPALIVE_STORE_ROOT="$STORE"
export KEEPALIVE_SIGNING_IDENTITY=-
export KEEPALIVE_SKIP_KEYCHAIN_GRANT=1
export KEEPALIVE_SKIP_LSREGISTER=1
export KEEPALIVE_DOWNLOAD_URL="file://$PINZIP"
export KEEPALIVE_TEST_SKIP_STOCK_SIGNATURE=1
export KEEPALIVE_TEST_SKIP_PROCESS_WAIT=1
export KEEPALIVE_UPDATE_TEST_ROOT_KEYS="$WORK/test-keys.json"
export KEEPALIVE_UPDATE_TEST_SKIP_SIGNATURE=1
export KEEPALIVE_UPDATE_TEST_SKIP_ENGINE_CHECKS=1
export KEEPALIVE_UPDATE_TEST_MANIFEST_URL="file://$WORK/no-live-manifest.json"
export KEEPALIVE_DIA_APP="$WORK/no-such-Dia.app"

RERUN_HINT="Move it out of Applications, then run the install command again:
  curl -fsSL https://arc.axu.dev/install | bash"
mkdir -p "$DEST/Contents"
plutil -create xml1 "$DEST/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string com.example.NotArc "$DEST/Contents/Info.plist"
if printf '\n' | ARC_ALIVE_LAUNCHED_BY=curl "$PKG/Install Arc Alive.command" >"$WORK/curl-fail.out" 2>&1; then
  echo "installer replaced an app that is not Arc" >&2; exit 1
fi
grep -qF "$RERUN_HINT" "$WORK/curl-fail.out" || { cat "$WORK/curl-fail.out"; echo "curl-mode failure did not show the command" >&2; exit 1; }
if grep -q "close this window\|open this installer" "$WORK/curl-fail.out"; then cat "$WORK/curl-fail.out"; echo "curl-mode failure has Finder text" >&2; exit 1; fi
if printf '\n' | ARC_ALIVE_LAUNCHED_BY=curl "$PKG/Install Arc Alive.command" --app "$WORK/My Arc.app" >"$WORK/curl-fail-args.out" 2>&1; then
  echo "installer replaced an app that is not Arc" >&2; exit 1
fi
grep -qF "  curl -fsSL https://arc.axu.dev/install | bash -s -- --app $(printf %q "$WORK/My Arc.app")" "$WORK/curl-fail-args.out" ||
  { cat "$WORK/curl-fail-args.out"; echo "curl-mode failure did not repeat the options" >&2; exit 1; }
if printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/finder-fail.out" 2>&1; then
  echo "installer replaced an app that is not Arc" >&2; exit 1
fi
grep -qF "Move it out of Applications, then open this installer again." "$WORK/finder-fail.out" &&
  grep -qF "Press Return to close this window." "$WORK/finder-fail.out" || { cat "$WORK/finder-fail.out"; echo "Finder-mode failure text changed" >&2; exit 1; }
if grep -qF "arc.axu.dev" "$WORK/finder-fail.out"; then cat "$WORK/finder-fail.out"; echo "Finder-mode failure shows the install command" >&2; exit 1; fi
rm -rf "$DEST"

ditto "$OFFICIAL" "$DEST"
python3 "$ROOT/updater/Tests/ArcAliveUpdaterTests/Fixtures/test_update_server.py" "$WORK/live" "$WORK/live-port" >/dev/null 2>&1 &
LIVE_SERVER=$!
for _ in $(seq 100); do [ -s "$WORK/live-port" ] && break; sleep 0.05; done
if printf '\n' | KEEPALIVE_UPDATE_TEST_MANIFEST_URL="http://127.0.0.1:$(cat "$WORK/live-port")/stable.json" \
   "$PKG/Install Arc Alive.command" >"$WORK/bad-live-runtime.out" 2>&1; then
  kill "$LIVE_SERVER"; echo "installer accepted a live runtime with a bad hash" >&2; exit 1
fi
kill "$LIVE_SERVER"; wait "$LIVE_SERVER" 2>/dev/null || true
grep -qF "Arc was not changed." "$WORK/bad-live-runtime.out" || { cat "$WORK/bad-live-runtime.out"; echo "bad live runtime failure text changed" >&2; exit 1; }
BAD_LIVE_LOG="$(ls -t "$FAKEHOME/Library/Logs/Arc Alive/"install-*.log | head -n 1)"
grep -q "install_manifest_chosen .*source=live" "$BAD_LIVE_LOG" || { cat "$BAD_LIVE_LOG"; echo "newer live manifest was not chosen" >&2; exit 1; }
if grep -qi "manifest" "$WORK/bad-live-runtime.out"; then cat "$WORK/bad-live-runtime.out"; echo "manifest choice shown to the user" >&2; exit 1; fi
[ ! -e "$DEST/Contents/Resources/keepalive-install.txt" ] && [ "$(sha256 "$DEST/Contents/MacOS/Arc")" = "$EXEC_SHA" ] ||
  { echo "a bad live runtime changed Arc" >&2; exit 1; }
[ ! -e "$STORE" ] || { echo "a bad live runtime left the store behind" >&2; exit 1; }
rm -rf "$DEST"

printf '\n' | ARC_ALIVE_LAUNCHED_BY=curl "$PKG/Install Arc Alive.command" >"$WORK/install.out" 2>&1
[ -d "$DEST/Contents" ] || { cat "$WORK/install.out"; echo "missing installed shell" >&2; exit 1; }
grep -qF "Press Return to install, or press Control-C to cancel." "$WORK/install.out" || { cat "$WORK/install.out"; echo "curl-mode confirmation missing" >&2; exit 1; }
[ "$(tail -n 1 "$WORK/install.out")" = "Done. Open Arc as usual." ] || { cat "$WORK/install.out"; echo "curl-mode install did not end with Done" >&2; exit 1; }
if grep -q "close this window" "$WORK/install.out"; then cat "$WORK/install.out"; echo "curl-mode install has Finder text" >&2; exit 1; fi
grep -q "install_manifest_chosen .*source=seed" "$(ls -t "$FAKEHOME/Library/Logs/Arc Alive/"install-*.log | head -n 1)" ||
  { echo "seed manifest choice not logged" >&2; exit 1; }
[ "$(sed -n 's/^format: //p' "$DEST/Contents/Resources/keepalive-install.txt")" = 2 ]
[ "$(sed -n 's/^store: //p' "$DEST/Contents/Resources/keepalive-install.txt")" = "$STORE" ]
[ "$(readlink "$DEST/Contents/Frameworks/ArcCore.framework")" = "$STORE/Active/ArcCore.framework" ]
[ "$(readlink "$DEST/Contents/Frameworks/ArcKeepAlive.dylib")" = "$STORE/Active/Runtime/ArcKeepAlive.dylib" ]
codesign --verify --deep --strict=sideband "$DEST"
FIRST_CDHASH="$(cdhash "$DEST")"
[ -n "$FIRST_CDHASH" ]
STORE_ENGINE="$STORE/Engines.noindex/2026112601/ArcCore.framework"
[ "$(tree_hash "$STORE_ENGINE")" = "$ENGINE_TREE" ] || { echo "installing the shell changed the stored engine" >&2; exit 1; }
[ "$(tree_hash "$STORE/Runtimes/14")" = "$RUNTIME_TREE" ] || { echo "installing the shell changed the stored runtime" >&2; exit 1; }

mkdir -p "$STORE/Engines.noindex/2026112603"
ditto "$STORE/Engines.noindex/2026112601/ArcCore.framework" "$STORE/Engines.noindex/2026112603/ArcCore.framework"
cp "$STORE/Engines.noindex/2026112601/engine.json" "$STORE/Engines.noindex/2026112603/engine.json"
mkdir -p "$STORE/Generations/2"
ln -s ../../Engines.noindex/2026112603/ArcCore.framework "$STORE/Generations/2/ArcCore.framework"
ln -s ../../Runtimes/14 "$STORE/Generations/2/Runtime"
cp "$STORE/Generations/1/generation.json" "$STORE/Generations/1/release-notes.html" "$STORE/Generations/2/"
ln -s Generations/2 "$STORE/.Active.test"
mv "$STORE/.Active.test" "$STORE/Active"
SECOND_CDHASH="$(cdhash "$DEST")"
[ "$FIRST_CDHASH" = "$SECOND_CDHASH" ] || { echo "shell cdhash changed across engine swap" >&2; exit 1; }

printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/rerun.out" 2>&1
RERUN_CDHASH="$(cdhash "$DEST")"
[ "$FIRST_CDHASH" = "$RERUN_CDHASH" ] || { echo "installer rerun changed the shell cdhash" >&2; exit 1; }
if grep -q "Dia" "$WORK/install.out" "$WORK/rerun.out" || [ -e "$FAKEHOME/import-calls.txt" ]; then
  echo "Dia import offered without Dia" >&2; exit 1
fi

DIA_DATA_TEST="$FAKEHOME/Library/Application Support/Dia/User Data"
mkdir -p "$DIA_DATA_TEST"
printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/dia-dataonly.out" 2>&1
if grep -q "Bring your tabs" "$WORK/dia-dataonly.out"; then echo "Dia import offered without Dia.app" >&2; exit 1; fi
mkdir -p "$KEEPALIVE_DIA_APP"
printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/dia-no.out" 2>&1
grep -qF "Bring your tabs and logins over from Dia? This replaces your current Arc data. (y/N)" "$WORK/dia-no.out" ||
  { cat "$WORK/dia-no.out"; echo "Dia import not offered" >&2; exit 1; }
[ ! -e "$FAKEHOME/import-calls.txt" ] || { echo "Dia import ran without a yes" >&2; exit 1; }
printf 'y\n' | "$PKG/Install Arc Alive.command" >"$WORK/dia-yes.out" 2>&1
grep -qF "Your Dia tabs and logins are now in Arc." "$WORK/dia-yes.out" || { cat "$WORK/dia-yes.out"; echo "Dia import success not reported" >&2; exit 1; }
grep -qF "to read Dia's saved logins" "$WORK/dia-yes.out" || { echo "importer notice not shown" >&2; exit 1; }
[ "$(cat "$FAKEHOME/import-calls.txt")" = "dia --log-file $(ls -t "$FAKEHOME/Library/Logs/Arc Alive/"install-*.log | head -n 1) --arc-app $DEST" ] ||
  { cat "$FAKEHOME/import-calls.txt"; echo "unexpected importer arguments" >&2; exit 1; }
grep -qF "Arc Alive is already installed" "$WORK/dia-yes.out" || { echo "installer did not finish after the import" >&2; exit 1; }
printf '4\n' > "$FAKEHOME/import-status"
printf 'yes\n' | "$PKG/Install Arc Alive.command" >"$WORK/dia-fail.out" 2>&1
grep -qF "Dia's saved logins could not be read, so nothing was brought over from Dia and your Arc data is unchanged." "$WORK/dia-fail.out" ||
  { cat "$WORK/dia-fail.out"; echo "Dia import failure not reported" >&2; exit 1; }
grep -q "^Details: ~/Library/Logs/Arc Alive/install-" "$WORK/dia-fail.out" || { echo "failure without log path" >&2; exit 1; }
grep -qF "arc-alive-import exit status 4" "$(ls -t "$FAKEHOME/Library/Logs/Arc Alive/"install-*.log | head -n 1)" || { echo "importer status not logged" >&2; exit 1; }
rm -rf "$FAKEHOME/Library/Application Support/Dia" "$FAKEHOME/import-status" "$KEEPALIVE_DIA_APP"

SUPPORT_TEST="$FAKEHOME/Library/Application Support/Arc Alive"
rm -f "$FAKEHOME/import-calls.txt"
printf '{\n  "state" : "placing",\n  "aside" : null\n}\n' > "$SUPPORT_TEST/import-pending.json"
printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/recover.out" 2>&1
grep -q "^recover --log-file " "$FAKEHOME/import-calls.txt" || { cat "$WORK/recover.out"; echo "interrupted import not recovered" >&2; exit 1; }
grep -qF "over from Dia?" "$WORK/recover.out" && { echo "Dia question asked without Dia" >&2; exit 1; }
rm -f "$FAKEHOME/import-calls.txt" "$SUPPORT_TEST/import-pending.json"

mv "$DEST" "$WORK/shell-copy.app"
KEEPALIVE_SOURCE_VERIFIED=1 KEEPALIVE_SKIP_KEYCHAIN_GRANT=1 KEEPALIVE_SKIP_VERIFY=1 \
  "$PAYLOAD/apply.sh" "$OFFICIAL" "$DEST" >/dev/null
[ "$(sed -n 's/^format: //p' "$DEST/Contents/Resources/keepalive-install.txt")" = 1 ]
mv "$DEST" "$WORK/format1.app"
ditto "$WORK/format1.app" "$DEST"
sed -i '' 's/^engine: .*/engine: replacement/' "$DEST/Contents/Resources/keepalive-install.txt"
printf 'version: 999.0.0.0\n' > "$DEST/Contents/Resources/keepalive-engine.txt"
if printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/downgrade.out" 2>&1; then
  echo "migration onto an older engine was not refused" >&2; exit 1
fi
grep -q "newer engine" "$WORK/downgrade.out" || { cat "$WORK/downgrade.out"; exit 1; }
grep -qF "Press Return to close this window." "$WORK/downgrade.out" || { cat "$WORK/downgrade.out"; echo "Finder-mode close prompt missing" >&2; exit 1; }
[ "$(sed -n 's/^format: //p' "$DEST/Contents/Resources/keepalive-install.txt")" = 1 ]
rm -rf "$DEST"
mv "$WORK/format1.app" "$DEST"
printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/migrate.out" 2>&1
grep -qF "Press Return to install, or close this window to cancel." "$WORK/migrate.out" || { cat "$WORK/migrate.out"; echo "Finder-mode confirmation changed" >&2; exit 1; }
[ "$(sed -n 's/^format: //p' "$DEST/Contents/Resources/keepalive-install.txt")" = 2 ]
codesign --verify --deep --strict=sideband "$DEST"
[ "$(cdhash "$DEST")" = "$FIRST_CDHASH" ]

[ "$(tree_hash "$STORE_ENGINE")" = "$ENGINE_TREE" ] || { echo "migrating changed the stored engine" >&2; exit 1; }

mkdir -p "$SUPPORT_TEST/Profile Backups"
printf 'uid\n' > "$SUPPORT_TEST/local-user.json"
python3 -c 'import json, sys; assert json.load(open(sys.argv[1])) == {"version": 2}' "$SUPPORT_TEST/config.json" ||
  { echo "apply.sh did not write a sparse config.json" >&2; exit 1; }
printf '{}\n' > "$SUPPORT_TEST/config.json.before-sparse"
IMPORT_ASIDE="$SUPPORT_TEST/Arc profile before import 2026-11-27-120000"
mkdir -p "$IMPORT_ASIDE/User Data"
printf '{\n  "state" : "imported",\n  "aside" : "%s"\n}\n' "$IMPORT_ASIDE" > "$SUPPORT_TEST/import-pending.json"
printf '\n' | "$PKG/Uninstall Arc Alive.command" >"$WORK/uninstall.out" 2>&1
grep -qF "Press Return to uninstall, or close this window to cancel." "$WORK/uninstall.out" || { cat "$WORK/uninstall.out"; echo "uninstall confirmation changed" >&2; exit 1; }
[ ! -e "$SUPPORT_TEST/config.json" ] && [ ! -e "$SUPPORT_TEST/config.json.before-sparse" ] || { echo "config files were not removed" >&2; exit 1; }
grep -qF "Your Arc data from before the import is still in ~/Library/Application Support/Arc Alive/Arc profile before import 2026-11-27-120000." "$WORK/uninstall.out" ||
  { cat "$WORK/uninstall.out"; echo "kept import profile not reported" >&2; exit 1; }
[ -d "$IMPORT_ASIDE/User Data" ] || { echo "uninstaller removed the profile kept by an import" >&2; exit 1; }
[ ! -e "$FAKEHOME/import-calls.txt" ] || { echo "uninstaller ran the importer for a finished import" >&2; exit 1; }
rm -rf "$IMPORT_ASIDE" "$SUPPORT_TEST/import-pending.json"
[ ! -e "$STORE" ] || { echo "store was not removed" >&2; exit 1; }
[ ! -e "$DEST/Contents/Resources/keepalive-install.txt" ] || { echo "official Arc was not restored" >&2; exit 1; }
[ -f "$SUPPORT_TEST/local-user.json" ] || { echo "local-user.json was not kept" >&2; exit 1; }
[ ! -e "$SUPPORT_TEST/Profile Backups" ] || { echo "empty Profile Backups folder was not removed" >&2; exit 1; }
mkdir -p "$SUPPORT_TEST/Profile Backups"
printf 'backup\n' > "$SUPPORT_TEST/Profile Backups/backup"
"$PKG/Uninstall Arc Alive.command" >"$WORK/uninstall-again.out" 2>&1
[ -f "$SUPPORT_TEST/Profile Backups/backup" ] || { echo "a real profile backup was removed" >&2; exit 1; }

NEWER="$WORK/newer/Arc.app"
ditto "$OFFICIAL" "$NEWER"
plutil -replace CFBundleShortVersionString -string 9.9.9 "$NEWER/Contents/Info.plist"
plutil -replace CFBundleVersion -string 99999 "$NEWER/Contents/Info.plist"
NEWER_SHA="$(sha256 "$NEWER/Contents/MacOS/Arc")"
rm -rf "$DEST"
ditto "$NEWER" "$DEST"
if printf '\n' | KEEPALIVE_TEST_SKIP_STOCK_SIGNATURE='' ARC_ALIVE_LAUNCHED_BY=curl "$PKG/Install Arc Alive.command" >"$WORK/newer-changed.out" 2>&1; then
  echo "installer accepted a newer Arc without an intact official signature" >&2; exit 1
fi
grep -qF "Arc in Applications has been changed, so Arc Alive cannot use it. Install Arc again from arc.net, then run the install command again:" "$WORK/newer-changed.out" ||
  { cat "$WORK/newer-changed.out"; echo "changed newer Arc failure text changed" >&2; exit 1; }
if grep -qi "latest" "$WORK/newer-changed.out"; then cat "$WORK/newer-changed.out"; echo "failure points to a newer installer" >&2; exit 1; fi
[ "$(sha256 "$DEST/Contents/MacOS/Arc")" = "$NEWER_SHA" ] && [ ! -e "$DEST/Contents/Resources/keepalive-install.txt" ] ||
  { echo "a refused newer Arc was changed" >&2; exit 1; }

plutil -replace CFBundleShortVersionString -string 999.0.0.0 "$DEST/Contents/Frameworks/ArcCore.framework/Versions/A/Resources/Info.plist"
if printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/newer-engine.out" 2>&1; then
  echo "installer replaced an Arc whose engine is newer than Arc Alive's" >&2; exit 1
fi
grep -qF "Your Arc uses a newer Chromium engine (999.0.0.0) than Arc Alive (159.0.8154.34)" "$WORK/newer-engine.out" ||
  { cat "$WORK/newer-engine.out"; echo "newer stock engine failure text changed" >&2; exit 1; }
[ "$(sha256 "$DEST/Contents/MacOS/Arc")" = "$NEWER_SHA" ] && [ ! -e "$DEST/Contents/Resources/keepalive-install.txt" ] ||
  { echo "a newer stock engine refusal changed Arc" >&2; exit 1; }
rm -rf "$DEST"

ditto "$NEWER" "$DEST"
printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/newer-official.out" 2>&1 ||
  { cat "$WORK/newer-official.out"; echo "installer refused a newer official Arc" >&2; exit 1; }
grep -qF "Arc Alive does not support Arc 9.9.9 yet, so it installs Arc $VERSION instead." "$WORK/newer-official.out" ||
  { cat "$WORK/newer-official.out"; echo "newer official Arc notice missing" >&2; exit 1; }
grep -q "warning: installed Arc 9.9.9 (99999) is official but not known-good" "$(ls -t "$FAKEHOME/Library/Logs/Arc Alive/"install-*.log | head -n 1)" ||
  { echo "app downgrade not logged" >&2; exit 1; }
[ "$(sed -n 's/^format: //p' "$DEST/Contents/Resources/keepalive-install.txt")" = 2 ] &&
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$DEST/Contents/Info.plist")" = "$BUILD" ] ||
  { echo "newer official Arc was not replaced by the pinned release" >&2; exit 1; }
codesign --verify --deep --strict=sideband "$DEST"

build_of() { /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$DEST/Contents/Info.plist"; }
rm -rf "$DEST" "$STORE"
ditto "$OFFICIAL" "$DEST"
plutil -replace CFBundleShortVersionString -string "$KEPT_VERSION" "$DEST/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$KEPT_BUILD" "$DEST/Contents/Info.plist"
printf '\n' | KEEPALIVE_DOWNLOAD_URL="file://$WORK/no-download.zip" "$PKG/Install Arc Alive.command" >"$WORK/kept.out" 2>&1 ||
  { cat "$WORK/kept.out"; echo "installer refused a newer known Arc" >&2; exit 1; }
[ "$(build_of)" = "$KEPT_BUILD" ] && [ "$(sed -n 's/^format: //p' "$DEST/Contents/Resources/keepalive-install.txt")" = 2 ] ||
  { cat "$WORK/kept.out"; echo "a newer known Arc was not kept and patched" >&2; exit 1; }
[ "$(plutil -extract arc_build raw "$STORE/store.json")" = "$KEPT_BUILD" ] || { echo "store does not record the kept Arc build" >&2; exit 1; }
KEPT_CDHASH="$(cdhash "$DEST")"
printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/kept-rerun.out" 2>&1 ||
  { cat "$WORK/kept-rerun.out"; echo "installer rerun refused a kept newer Arc" >&2; exit 1; }
grep -qF "Arc Alive is already installed. Open Arc as usual." "$WORK/kept-rerun.out" && [ "$(cdhash "$DEST")" = "$KEPT_CDHASH" ] ||
  { cat "$WORK/kept-rerun.out"; echo "installer rerun changed a kept newer Arc" >&2; exit 1; }
printf 'changed\n' > "$DEST/Contents/Resources/changed.txt"
if printf '\n' | "$PKG/Install Arc Alive.command" >"$WORK/kept-changed.out" 2>&1; then
  echo "installer accepted a changed newer Arc Alive" >&2; exit 1
fi
grep -qF "Arc in Applications has been changed" "$WORK/kept-changed.out" && [ "$(build_of)" = "$KEPT_BUILD" ] ||
  { cat "$WORK/kept-changed.out"; echo "a changed newer Arc Alive was downgraded" >&2; exit 1; }

test_older_arc() {
  local version="$1" build="$2" older="$WORK/older-$2/Arc.app" out="$WORK/older-$2" shell_cdhash
  ditto "$OFFICIAL" "$older"
  plutil -replace CFBundleShortVersionString -string "$version" "$older/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$build" "$older/Contents/Info.plist"

  rm -rf "$DEST" "$STORE"
  ditto "$older" "$DEST"
  printf '\n' | "$PKG/Install Arc Alive.command" >"$out-official.out" 2>&1 ||
    { cat "$out-official.out"; echo "installer refused official Arc $version" >&2; exit 1; }
  [ "$(build_of)" = "$BUILD" ] || { cat "$out-official.out"; echo "official Arc $version was not replaced by the pinned release" >&2; exit 1; }

  rm -rf "$DEST" "$STORE"
  ditto "$older" "$DEST"
  printf '\n' | KEEPALIVE_DOWNLOAD_URL="file://$WORK/no-download.zip" "$PKG/Install Arc Alive.command" >"$out-fallback.out" 2>&1 ||
    { cat "$out-fallback.out"; echo "installer did not fall back to Arc $version" >&2; exit 1; }
  [ "$(build_of)" = "$build" ] || { cat "$out-fallback.out"; echo "fallback did not patch Arc $version" >&2; exit 1; }
  shell_cdhash="$(cdhash "$DEST")"
  printf '\n' | "$PKG/Install Arc Alive.command" >"$out-rerun.out" 2>&1 ||
    { cat "$out-rerun.out"; echo "installer rerun refused Arc Alive on Arc $version" >&2; exit 1; }
  grep -qF "Arc Alive is already installed. Open Arc as usual." "$out-rerun.out" && [ "$(cdhash "$DEST")" = "$shell_cdhash" ] &&
    [ "$(plutil -extract arc_build raw "$STORE/store.json")" = "$build" ] ||
    { cat "$out-rerun.out"; echo "installer rerun changed Arc Alive on Arc $version" >&2; exit 1; }

  ditto "$DEST" "$out-shell.app"
  printf 'changed\n' > "$DEST/Contents/Resources/changed.txt"
  printf '\n' | "$PKG/Install Arc Alive.command" >"$out-changed.out" 2>&1 ||
    { cat "$out-changed.out"; echo "installer did not repair Arc Alive on Arc $version" >&2; exit 1; }
  [ "$(build_of)" = "$BUILD" ] && [ "$(plutil -extract arc_build raw "$STORE/store.json")" = "$BUILD" ] &&
    codesign --verify --deep --strict=sideband "$DEST" ||
    { cat "$out-changed.out"; echo "changed Arc Alive on Arc $version was not rebuilt from the pinned release" >&2; exit 1; }

  rm -rf "$DEST"
  ditto "$out-shell.app" "$DEST"
  printf '\n' | "$PKG/Uninstall Arc Alive.command" >"$out-uninstall.out" 2>&1 ||
    { cat "$out-uninstall.out"; echo "uninstall failed for Arc Alive on Arc $version" >&2; exit 1; }
  [ "$(build_of)" = "$BUILD" ] && [ ! -e "$DEST/Contents/Resources/keepalive-install.txt" ] && [ ! -e "$STORE" ] ||
    { cat "$out-uninstall.out"; echo "uninstall of Arc Alive on Arc $version did not restore the pinned official Arc" >&2; exit 1; }
}
test_older_arc "$OLDER_VERSION" "$OLDER_BUILD"
test_older_arc "$MIDDLE_VERSION" "$MIDDLE_BUILD"

echo "shell format sandbox test passed"
echo "curl-mode install output:"
cat "$WORK/install.out"
echo "curl-mode failure output:"
cat "$WORK/curl-fail.out"
echo "Finder-mode failure output:"
cat "$WORK/finder-fail.out"
echo "rerun output:"
cat "$WORK/rerun.out"
echo "Dia import output:"
cat "$WORK/dia-yes.out"
echo "Dia import failure output:"
cat "$WORK/dia-fail.out"
echo "migration output:"
cat "$WORK/migrate.out"
echo "uninstall output:"
cat "$WORK/uninstall.out"
echo "shell cdhash: $FIRST_CDHASH"
