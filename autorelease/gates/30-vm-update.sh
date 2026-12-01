#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

write_server_script() {
  cat > "$VM_WORK/server.py" <<'PY'
import http.server
import os
import ssl
import sys

root = sys.argv[1]
os.chdir(root)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(os.path.join(root, 'cert.pem'), os.path.join(root, 'key.pem'))
server = http.server.ThreadingHTTPServer(('127.0.0.1', 18443), http.server.SimpleHTTPRequestHandler)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
}

write_install_script() {
  cat > "$VM_WORK/install-current.sh" <<'EOS'
#!/bin/bash
set -euo pipefail
if [ -d '/Users/Shared/Arc Alive/Active' ] && [ -d '/Applications/Arc.app' ]; then
  echo 'current Arc Alive installation already present'
  exit 0
fi
url="$1"
sha="$2"
size="$3"
work="$(mktemp -d /tmp/arc-alive-current.XXXXXX)"
trap 'rm -rf "$work"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 -o "$work/installer.zip" "$url"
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
  python3 - "$ARC_DIST_REPO/docs/update/v1/stable.json" "$VM_WORK/payload.json" "$(target_version)" "$BUILD_ID" "$(stat -f %z "$ENGINE_ASSET")" "$TREE_HASH" "$UNPACKED_SIZE" <<'PY'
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
  local tool keydir existing
  [ -n "${ARC_DIST_REPO:-}" ] || die "ARC_DIST_REPO is not set"
  keydir="${ARC_RELEASE_KEY_DIR:-$HOME/.arc-alive-release}"
  existing="$ARC_DIST_REPO/docs/update/v1/stable.json"
  require_file "$existing" "published stable manifest missing: $existing"
  require_file "$keydir/delegation.json" "release delegation missing: $keydir/delegation.json"
  require_file "$keydir/release.ed25519.json" "release signing key missing: $keydir/release.ed25519.json"
  patch_manifest
  tool="$ARC_DIST_REPO/scripts/release-tool.sh"
  require_file "$tool" "release-tool.sh missing: $tool"
  "$tool" manifest sign --payload "$VM_WORK/payload.json" --existing "$existing" \
    --delegation "$keydir/delegation.json" --release-key "$keydir/release.ed25519.json" \
    --output "$VM_WORK/serve/stable.json" >"$VM_WORK/sign-output.json" 2>"$VM_WORK/sign-stderr.log" ||
    die "could not sign the local candidate manifest"
}

make_server_material() {
  mkdir -p "$VM_WORK/serve"
  cp "$ENGINE_ASSET" "$VM_WORK/serve/engine-asset.zip"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=localhost' \
    -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \
    -addext 'extendedKeyUsage=serverAuth' \
    -keyout "$VM_WORK/serve/key.pem" -out "$VM_WORK/serve/cert.pem" >/dev/null 2>&1 ||
    die "could not create the local HTTPS certificate"
  write_server_script
  cp "$VM_WORK/server.py" "$VM_WORK/serve/server.py"
  CERT_SHA256="$(openssl x509 -in "$VM_WORK/serve/cert.pem" -outform DER 2>/dev/null | shasum -a 256 | awk '{print $1}')"
  [ -n "$CERT_SHA256" ] || die "could not hash the local HTTPS certificate"
}

install_current_release() {
  local install_script url sha size
  install_script="$ARC_DIST_REPO/docs/install"
  require_file "$install_script" "published installer script missing: $install_script"
  url="$(sed -n 's/.*installer_url="\(.*\)".*/\1/p' "$install_script" | head -n 1)"
  sha="$(sed -n 's/.*installer_sha256="\(.*\)".*/\1/p' "$install_script" | head -n 1)"
  size="$(sed -n 's/.*installer_size=\([0-9]*\).*/\1/p' "$install_script" | head -n 1)"
  [[ "$url" =~ ^https:// ]] || die "could not parse installer URL from docs/install"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "could not parse installer sha256 from docs/install"
  [[ "$size" =~ ^[0-9]+$ ]] || die "could not parse installer size from docs/install"
  write_install_script
  vm_scp "$VM_WORK/install-current.sh" "$ARC_VM_HOST:/tmp/arc-alive-install-current.sh" >/dev/null || die "could not copy the installer driver to the VM"
  if ! run_bounded 1800 vm_ssh "bash /tmp/arc-alive-install-current.sh '$url' '$sha' '$size' < /dev/null"; then
    die "installing the currently published release failed in $ARC_VM_HOST"
  fi
}

cleanup_vm_update() {
  vm_ssh "if [ -f /tmp/arc-alive-candidate-server.pid ]; then kill \$(cat /tmp/arc-alive-candidate-server.pid) 2>/dev/null || true; fi" >/dev/null 2>&1 || true
  if [ -n "${CERT_SHA256:-}" ]; then
    vm_ssh "sudo security delete-certificate -Z '$CERT_SHA256' /Library/Keychains/System.keychain" >/dev/null 2>&1 || true
  fi
  vm_ssh "pkill -TERM -f '/Applications/Arc.app' 2>/dev/null || true" >/dev/null 2>&1 || true
  stop_vm_if_started
}

run_candidate_update() {
  local store updater check_output activate_output active_version pid count
  store='/Users/Shared/Arc Alive'
  updater="$store/Runtimes/5/bin/arc-alive-update"
  vm_ssh "test -x '$updater'" || die "installed updater binary missing in VM: $updater"
  rsync -a -e "ssh -F '$(vm_ssh_config)' -o BatchMode=yes" "$VM_WORK/serve/" "$ARC_VM_HOST:/tmp/arc-alive-candidate-server/" || die "could not copy the local update server to the VM"
  vm_ssh "chmod 600 /tmp/arc-alive-candidate-server/key.pem && sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain /tmp/arc-alive-candidate-server/cert.pem" ||
    die "could not trust the local HTTPS certificate in the VM"
  vm_ssh "cd /tmp/arc-alive-candidate-server && rm -f server.log server.pid && nohup python3 server.py /tmp/arc-alive-candidate-server >server.log 2>&1 & echo \$! > server.pid" ||
    die "could not start the local HTTPS update server in the VM"
  sleep 2
  vm_ssh "kill -0 \$(cat /tmp/arc-alive-candidate-server/server.pid)" || die "local HTTPS update server exited in the VM"
  set +e
  check_output="$(run_bounded 900 vm_ssh "'$updater' check --manual --store '$store' --manifest-url https://localhost:18443/stable.json < /dev/null" 2>&1)"
  count=$?
  set -e
  printf '%s\n' "$check_output"
  [ "$count" -eq 0 ] || die "updater check against the local candidate manifest failed"
  printf '%s\n' "$check_output" | grep -q '"result"[[:space:]]*:[[:space:]]*"staged"' || die "updater did not stage the candidate"
  set +e
  activate_output="$(run_bounded 300 vm_ssh "'$updater' activate --store '$store' < /dev/null" 2>&1)"
  count=$?
  set -e
  printf '%s\n' "$activate_output"
  [ "$count" -eq 0 ] || die "updater activation failed"
  printf '%s\n' "$activate_output" | grep -q '"result"[[:space:]]*:[[:space:]]*"activated"' || die "updater did not activate the candidate"
  active_version="$(vm_ssh "/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' '$store/Active/ArcCore.framework/Versions/A/Resources/Info.plist' 2>/dev/null")" ||
    die "could not read the activated engine version"
  [ "$active_version" = "$(target_version)" ] || die "activated engine is $active_version, expected $(target_version)"
  vm_ssh "/usr/bin/open -a /Applications/Arc.app" || die "could not relaunch Arc on the candidate engine"
  pid=""
  for count in $(seq 1 45); do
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
  VM_WORK="$GATE_STATE_DIR/vm-update-work"
  rm -rf "$VM_WORK"
  mkdir -p "$VM_WORK"
  wait_for_no_build 7200
  ensure_vm_running
  trap cleanup_vm_update EXIT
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
  install_current_release
  run_candidate_update
}

gate_finish main build
