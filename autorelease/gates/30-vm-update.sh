#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

SERVER_ROOT=/tmp/arc-alive-candidate-server
SERVER_URL=https://localhost:18443

write_server_script() {
  cat > "$VM_WORK/serve/server.py" <<'PY'
import http.server
import os
import ssl
import sys

root = sys.argv[1]
os.chdir(root)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(os.path.join(root, 'chain.pem'), os.path.join(root, 'key.pem'))
server = http.server.ThreadingHTTPServer(('127.0.0.1', 18443), http.server.SimpleHTTPRequestHandler)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
}

write_install_script() {
  cat > "$VM_WORK/install-current.sh" <<'EOS'
#!/bin/bash
set -euo pipefail
if [ -e '/Users/Shared/Arc Alive' ] || [ -e '/Applications/Arc.app' ]; then
  echo 'the base VM image already contains Arc or an Arc Alive store; it must be clean' >&2
  exit 3
fi
url="$1"
sha="$2"
size="$3"
work="$(mktemp -d /tmp/arc-alive-current.XXXXXX)"
trap 'rm -rf "$work"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-all-errors -o "$work/installer.zip" "$url"
[ "$(stat -f %z "$work/installer.zip")" = "$size" ] || { echo 'installer size mismatch' >&2; exit 1; }
[ "$(shasum -a 256 "$work/installer.zip" | awk '{print $1}')" = "$sha" ] || { echo 'installer sha256 mismatch' >&2; exit 1; }
ditto -x -k "$work/installer.zip" "$work/unzipped"
python3 - <<'PY' | ARC_ALIVE_LAUNCHED_BY=curl /bin/bash "$work/unzipped/Arc Alive Installer/Install Arc Alive.command"
print('')
for _ in range(40):
    print('admin')
PY
[ -d '/Users/Shared/Arc Alive/Active' ] || { echo 'installer did not create the shared update store' >&2; exit 1; }
[ -d '/Applications/Arc.app' ] || { echo 'installer did not create /Applications/Arc.app' >&2; exit 1; }
EOS
  chmod +x "$VM_WORK/install-current.sh"
}

patch_manifest() {
  python3 - "$VM_WORK/published-stable.json" "$VM_WORK/payload.json" "$(target_version)" "$BUILD_ID" "$(stat -f %z "$ENGINE_ASSET")" "$TREE_HASH" "$UNPACKED_SIZE" <<'PY'
import base64
import datetime
import json
import sys

source, output, version, asset_sha, asset_size, tree_hash, unpacked_size = sys.argv[1:]
envelope = json.load(open(source))
payload = json.loads(base64.b64decode(envelope['payload']))
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
fmt = '%Y-%m-%dT%H:%M:%SZ'
old_engine = dict(payload['engines'][0])
old_serial = int(old_engine['serial'])
new_serial = old_serial + 1
engine = dict(old_engine)
engine['serial'] = new_serial
engine['name'] = version + '-gate'
engine['chromium'] = version
asset = dict(engine['asset'])
asset['sha256'] = asset_sha
asset['size'] = int(asset_size)
asset['tree_sha256'] = tree_hash
asset['unpacked_size'] = int(unpacked_size)
asset['urls'] = ['https://localhost:18443/engine-asset.zip']
engine['asset'] = asset
same = list(engine.get('same_profile_as', []))
if old_serial not in same:
    same.insert(0, old_serial)
engine['same_profile_as'] = same
payload['engines'][0] = engine
payload['serial'] = int(payload['serial']) + 1
payload['issued'] = now.strftime(fmt)
payload['expires'] = (now + datetime.timedelta(days=60)).strftime(fmt)
release = dict(payload['release'])
release['id'] = version + '-gate'
release['build'] = int(release['build']) + 1
release['engine'] = new_serial
release['title'] = 'Arc Alive gate candidate ' + version
payload['release'] = release
json.dump(payload, open(output, 'w'), sort_keys=True, separators=(',', ':'))
PY
}

make_candidate_manifest() {
  local tool keydir
  [ -n "${ARC_DIST_REPO:-}" ] || die "ARC_DIST_REPO is not set"
  keydir="${ARC_RELEASE_KEY_DIR:-$HOME/.arc-alive-release}"
  require_file "$keydir/delegation.json" "release delegation missing: $keydir/delegation.json"
  require_file "$keydir/release.ed25519.json" "release signing key missing: $keydir/release.ed25519.json"
  patch_manifest
  tool="$ARC_DIST_REPO/scripts/release-tool.sh"
  require_file "$tool" "release-tool.sh missing: $tool"
  "$tool" manifest sign --payload "$VM_WORK/payload.json" --existing "$VM_WORK/published-stable.json" \
    --delegation "$keydir/delegation.json" --release-key "$keydir/release.ed25519.json" \
    --output "$VM_WORK/serve/stable.json" >"$VM_WORK/sign-output.json" 2>"$VM_WORK/sign-stderr.log" ||
    die "could not sign the local candidate manifest: $(tail -n 1 "$VM_WORK/sign-stderr.log")"
}

make_server_material() {
  mkdir -p "$VM_WORK/serve"
  cp "$ENGINE_ASSET" "$VM_WORK/serve/engine-asset.zip"
  [ "$(sha256_file "$VM_WORK/serve/engine-asset.zip")" = "$BUILD_ID" ] || die "served engine asset copy does not match build-id"
  mint_test_leaf "$VM_WORK/serve" 'DNS:localhost,IP:127.0.0.1'
  cp "$ARC_TEST_CA_DIR/ca.pem" "$VM_WORK/serve/ca.pem"
  cat "$VM_WORK/serve/cert.pem" "$VM_WORK/serve/ca.pem" > "$VM_WORK/serve/chain.pem"
  write_server_script
}

published_release_runtime() {
  local serial
  serial="$(decode_manifest_payload "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin)["release"]["runtime"])')" ||
    die "could not read the release runtime from the published stable manifest"
  [[ "$serial" =~ ^[1-9][0-9]*$ ]] || die "published stable manifest has an invalid release runtime: $serial"
  printf '%s\n' "$serial"
}

install_current_release() {
  local install_script url sha size status installed
  install_script="$VM_WORK/published-install"
  published_file install > "$install_script"
  url="$(sed -n 's/.*installer_url="\(.*\)".*/\1/p' "$install_script" | head -n 1)"
  sha="$(sed -n 's/.*installer_sha256="\(.*\)".*/\1/p' "$install_script" | head -n 1)"
  size="$(sed -n 's/.*installer_size=\([0-9]*\).*/\1/p' "$install_script" | head -n 1)"
  [[ "$url" =~ ^https:// ]] || die "could not parse the installer URL from the published install script"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "could not parse the installer sha256 from the published install script"
  [[ "$size" =~ ^[0-9]+$ ]] || die "could not parse the installer size from the published install script"
  write_install_script
  vm_scp "$VM_WORK/install-current.sh" "$VM_SSH_HOST:/tmp/arc-alive-install-current.sh" >/dev/null || die "could not copy the installer driver to the VM"
  set +e
  run_bounded 1800 vm_ssh "bash /tmp/arc-alive-install-current.sh '$url' '$sha' '$size' < /dev/null"
  status=$?
  set -e
  [ "$status" -ne 3 ] || die "base VM $ARC_VM_BASE already contains Arc or an Arc Alive store; restore a clean base image"
  [ "$status" -eq 0 ] || die "installing the currently published release failed in the VM (status $status)"
  installed="$(vm_ssh "/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' '/Users/Shared/Arc Alive/Active/ArcCore.framework/Versions/A/Resources/Info.plist'")" ||
    die "could not read the installed engine version"
  [ "$installed" = "$PUBLISHED_ENGINE" ] || die "installed engine is $installed, but the published stable engine is $PUBLISHED_ENGINE"
  echo "installed the published release with engine $installed"
}

expect_updater_result() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
text, result, release = sys.argv[1:4]
objects = []
for line in text.splitlines():
    line = line.strip()
    if line.startswith('{'):
        try:
            objects.append(json.loads(line))
        except ValueError:
            pass
if not objects:
    raise SystemExit('no JSON output from the updater')
last = objects[-1]
if last.get('result') != result:
    raise SystemExit('updater result is %r (%s), expected %r' % (last.get('result'), last.get('reason') or last.get('error'), result))
if last.get('release_id') != release:
    raise SystemExit('updater release_id is %r, expected %r' % (last.get('release_id'), release))
PY
}

start_vm_server() {
  local i
  vm_rsync -a "$VM_WORK/serve/" "$VM_SSH_HOST:$SERVER_ROOT/" || die "could not copy the local update server to the VM"
  vm_ssh "chmod 600 $SERVER_ROOT/key.pem && cd $SERVER_ROOT && nohup python3 server.py $SERVER_ROOT >server.log 2>&1 </dev/null & echo \$! > $SERVER_ROOT/server.pid" ||
    die "could not start the local HTTPS update server in the VM"
  for i in $(seq 1 30); do
    if vm_ssh "curl -fsS --cacert $SERVER_ROOT/ca.pem -o /dev/null $SERVER_URL/stable.json" >/dev/null 2>&1; then
      break
    fi
    vm_ssh "kill -0 \$(cat $SERVER_ROOT/server.pid)" >/dev/null 2>&1 || die "local HTTPS update server exited in the VM: $(vm_ssh "tail -n 1 $SERVER_ROOT/server.log" 2>/dev/null)"
    [ "$i" -lt 30 ] || die "local HTTPS update server did not answer within 30s"
    sleep 1
  done
  vm_ssh "security verify-cert -q -L -p ssl -n localhost -c $SERVER_ROOT/cert.pem -c $SERVER_ROOT/ca.pem" ||
    die "test CA is not trusted for SSL in the base VM image $ARC_VM_BASE; trust $ARC_TEST_CA_DIR/ca.pem in its System keychain"
}

run_candidate_update() {
  local store updater check_output activate_output active_version pid count release
  store='/Users/Shared/Arc Alive'
  updater="$store/Runtimes/$PUBLISHED_RUNTIME/bin/arc-alive-update"
  release="$(target_version)-gate"
  vm_ssh "test -x '$updater'" || die "installed updater binary missing in VM: $updater"
  start_vm_server
  set +e
  check_output="$(run_bounded 900 vm_ssh "'$updater' check --manual --store '$store' --manifest-url $SERVER_URL/stable.json < /dev/null" 2>&1)"
  count=$?
  set -e
  printf '%s\n' "$check_output"
  [ "$count" -eq 0 ] || die "updater check against the local candidate manifest failed with status $count"
  expect_updater_result "$check_output" staged "$release" || die "updater did not stage the candidate"
  set +e
  activate_output="$(run_bounded 300 vm_ssh "'$updater' activate --store '$store' < /dev/null" 2>&1)"
  count=$?
  set -e
  printf '%s\n' "$activate_output"
  [ "$count" -eq 0 ] || die "updater activation failed with status $count"
  expect_updater_result "$activate_output" activated "$release" || die "updater did not activate the candidate"
  active_version="$(vm_ssh "/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' '$store/Active/ArcCore.framework/Versions/A/Resources/Info.plist' 2>/dev/null")" ||
    die "could not read the activated engine version"
  [ "$active_version" = "$(target_version)" ] || die "activated engine is $active_version, expected $(target_version)"
  vm_ssh "/usr/bin/open -a /Applications/Arc.app" || die "could not relaunch Arc on the candidate engine"
  pid=""
  for count in $(seq 1 90); do
    pid="$(vm_ssh "pgrep -f '^/Applications/Arc.app/Contents/MacOS/Arc' | head -n 1" 2>/dev/null | head -n 1)"
    [ -n "$pid" ] && break
    sleep 1
  done
  [ -n "$pid" ] || die "Arc did not relaunch after activation"
  sleep 20
  vm_ssh "kill -0 '$pid'" || die "Arc exited during the 20 second post-update smoke window"
  vm_ssh "lsof -p '$pid' 2>/dev/null | grep -q '$store/Active/ArcCore.framework\|$store/Engines.noindex'" ||
    die "relaunched Arc did not load the activated ArcCore framework"
  echo "candidate activated and Arc ran on engine $active_version"
}

main() {
  VM_WORK="$GATE_WORK/vm-update"
  mkdir -p "$VM_WORK/serve"
  check_test_ca
  wait_for_no_build 7200
  published_file update/v1/stable.json > "$VM_WORK/published-stable.json"
  PUBLISHED_ENGINE="$(decode_manifest_payload "$VM_WORK/published-stable.json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["engines"][0]["chromium"])')" ||
    die "could not decode the published stable manifest"
  PUBLISHED_RUNTIME="$(published_release_runtime "$VM_WORK/published-stable.json")"
  gate_unpack_engine
  TREE_HASH="$(framework_tree_hash "$FRAMEWORK_DIR")"
  UNPACKED_SIZE="$(python3 - "$FRAMEWORK_DIR" <<'PY'
import os, sys
root = sys.argv[1]
total = 0
for directory, _, files in os.walk(root):
    for name in files:
        path = os.path.join(directory, name)
        if not os.path.islink(path):
            total += os.path.getsize(path)
print(total)
PY
)"
  make_server_material
  make_candidate_manifest
  trap vm_cleanup_clone EXIT
  vm_start_clone
  install_current_release
  run_candidate_update
}

gate_finish main build
