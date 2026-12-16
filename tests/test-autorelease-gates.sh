#!/bin/bash
# shellcheck disable=SC2016
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/autorelease/gates/lib.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/arc-gates-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
FAILURES=0

pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; FAILURES=$((FAILURES + 1)); }
expect() { if "$@" >/dev/null 2>&1; then return 0; fi; return 1; }

mkdir -p "$WORK/bin" "$WORK/home" "$WORK/tart"
export HOME="$WORK/home"
export TART_STATE="$WORK/tart"
export ARC_TART="$WORK/bin/tart"
export ARC_T9="$WORK/t9"
export PATH="$WORK/bin:$PATH"

cat > "$WORK/bin/tart" <<'EOF'
#!/bin/bash
set -euo pipefail
# shellcheck disable=SC2016
echo "$*" >> "$TART_STATE/calls"
cmd="$1"
shift
state() { cat "$TART_STATE/vm.$1" 2>/dev/null; }
case "$cmd" in
  list)
    python3 - "$TART_STATE" <<'PY'
import glob, json, os, sys
vms = []
for path in sorted(glob.glob(os.path.join(sys.argv[1], 'vm.*'))):
    vms.append({'Source': 'local', 'Name': os.path.basename(path)[3:], 'State': open(path).read().strip()})
print(json.dumps(vms))
PY
    ;;
  get) [ -f "$TART_STATE/vm.$1" ] ;;
  clone)
    [ -f "$TART_STATE/vm.$1" ] || exit 1
    [ "$(state "$1")" = stopped ] || { echo "source running" >&2; exit 1; }
    [ -z "${TART_FAIL_CLONE:-}" ] || exit 1
    echo stopped > "$TART_STATE/vm.$2"
    ;;
  set) ;;
  run)
    echo running > "$TART_STATE/vm.$1"
    while [ "$(state "$1")" = running ]; do sleep 0.2; done
    ;;
  ip)
    for _ in $(seq 1 50); do
      [ "$(state "$1")" = running ] && { echo 192.168.64.9; exit 0; }
      sleep 0.1
    done
    exit 1
    ;;
  stop) [ -f "$TART_STATE/vm.$1" ] && echo stopped > "$TART_STATE/vm.$1" ;;
  delete)
    [ "$(state "$1")" = stopped ] || { echo "running" >&2; exit 1; }
    rm -f "$TART_STATE/vm.$1"
    ;;
  *) exit 2 ;;
esac
EOF
cat > "$WORK/bin/ssh" <<'EOF'
#!/bin/bash
echo "$*" >> "$TART_STATE/ssh-calls"
[ -z "${SSH_FAIL:-}" ]
EOF
chmod +x "$WORK/bin/tart" "$WORK/bin/ssh"

reset_tart() {
  rm -f "$TART_STATE"/vm.* "$TART_STATE/calls" "$TART_STATE/ssh-calls"
  echo stopped > "$TART_STATE/vm.alive-lab"
}

new_run() {
  local run="$WORK/run-$1"
  mkdir -p "$run"
  echo '{"version":"159.0.8154.40","previous_version":"159.0.8154.34","milestone":"159","chromium_hash":"0000000000000000000000000000000000000000"}' > "$run/target.json"
  printf '%s\n' "$run"
}

make_gate() {
  local name="$1" body="$2" mode="${3:-pre}"
  cat > "$WORK/$name.sh" <<EOF
#!/bin/bash
set -euo pipefail
# shellcheck disable=SC2016
. "$LIB"
gate_init "\$@"
main() {
$body
}
gate_finish main $mode
EOF
  chmod +x "$WORK/$name.sh"
}

clones() { ls "$TART_STATE" | sed -n 's/^vm\.\(arc-gate-.*\)$/\1/p'; }

reset_tart
make_gate 90-clone-ok '  trap vm_cleanup_clone EXIT
  vm_start_clone
  vm_ssh true || die "ssh failed"
  echo "clone=$VM_CLONE"'
run="$(new_run clone-ok)"
if "$WORK/90-clone-ok.sh" "$run" 2>"$WORK/err" && [ "$(cat "$run/gates/90-clone-ok.pass")" = pre ]; then
  pass "a VM gate passes and writes its pass file"
else
  fail "a VM gate passes and writes its pass file: $(cat "$WORK/err")"
fi
grep -q '^clone alive-lab arc-gate-90-clone-ok-' "$TART_STATE/calls" && pass "the gate clones the base VM" || fail "the gate clones the base VM"
! grep -q '^run alive-lab' "$TART_STATE/calls" && pass "the base VM is never started" || fail "the base VM is never started"
[ -z "$(clones)" ] && pass "the clone is deleted after a pass" || fail "the clone is deleted after a pass: $(clones)"
grep -q 'HostName 192.168.64.9' "$run/gates/90-clone-ok.work/ssh_config" 2>/dev/null &&
  fail "the work dir is removed after the gate" || pass "the work dir is removed after the gate"

reset_tart
make_gate 91-clone-fail '  trap vm_cleanup_clone EXIT
  vm_start_clone
  die "scenario failed on purpose"'
run="$(new_run clone-fail)"
if "$WORK/91-clone-fail.sh" "$run" 2>"$WORK/err"; then
  fail "a failing VM gate exits nonzero"
else
  pass "a failing VM gate exits nonzero"
fi
[ "$(tail -n 1 "$WORK/err")" = "FAIL 91-clone-fail: scenario failed on purpose" ] && pass "the reason is the last stderr line" || fail "the reason is the last stderr line: $(tail -n 1 "$WORK/err")"
[ ! -e "$run/gates/91-clone-fail.pass" ] && pass "no pass file after a failure" || fail "no pass file after a failure"
[ -z "$(clones)" ] && pass "the clone is deleted after a failure" || fail "the clone is deleted after a failure: $(clones)"

reset_tart
echo running > "$TART_STATE/vm.arc-gate-24-launch-smoke-old-1"
echo stopped > "$TART_STATE/vm.arc-gate-25-safe-storage-old-2"
run="$(new_run reap)"
if "$WORK/90-clone-ok.sh" "$run" 2>"$WORK/err"; then
  pass "stale gate clones do not block the next gate"
else
  fail "stale gate clones do not block the next gate: $(cat "$WORK/err")"
fi
[ -z "$(clones)" ] && pass "stale gate clones are removed" || fail "stale gate clones are removed: $(clones)"
[ -f "$TART_STATE/vm.alive-lab" ] && pass "the base VM is kept" || fail "the base VM is kept"

reset_tart
echo running > "$TART_STATE/vm.arc-lab"
run="$(new_run busy)"
if ARC_VM_SLOT_WAIT=0 "$WORK/90-clone-ok.sh" "$run" 2>"$WORK/err"; then
  fail "a gate refuses to start a second VM"
else
  grep -q 'another VM is still running after 0s: arc-lab' "$WORK/err" && pass "a gate refuses to start a second VM" || fail "a gate refuses to start a second VM: $(cat "$WORK/err")"
fi
! grep -q '^clone ' "$TART_STATE/calls" && pass "no clone while another VM runs" || fail "no clone while another VM runs"
[ "$(cat "$TART_STATE/vm.arc-lab")" = running ] && pass "another VM is left running" || fail "another VM is left running"

reset_tart
run="$(new_run sshfail)"
if SSH_FAIL=1 ARC_VM_SSH_WAIT=5 "$WORK/90-clone-ok.sh" "$run" 2>"$WORK/err"; then
  fail "a clone that never answers ssh fails the gate"
else
  pass "a clone that never answers ssh fails the gate"
fi
[ -z "$(clones)" ] && pass "the clone is deleted when ssh never answers" || fail "the clone is deleted when ssh never answers: $(clones)"

reset_tart
make_gate 92-term '  trap vm_cleanup_clone EXIT
  vm_start_clone
  sleep 30'
run="$(new_run term)"
"$WORK/92-term.sh" "$run" 2>"$WORK/err" &
gate_pid=$!
for _ in $(seq 1 100); do
  [ -n "$(clones)" ] && [ "$(cat "$TART_STATE/vm.$(clones | head -n 1)" 2>/dev/null)" = running ] && break
  sleep 0.1
done
sleep 0.5
kill -TERM "$gate_pid"
if wait "$gate_pid"; then fail "a terminated gate exits nonzero"; else pass "a terminated gate exits nonzero"; fi
[ -z "$(clones)" ] && pass "the clone is deleted when the gate is terminated" || fail "the clone is deleted when the gate is terminated: $(clones)"
[ ! -e "$run/gates/92-term.pass" ] && pass "no pass file when terminated" || fail "no pass file when terminated"

reset_tart
make_gate 93-build '  echo checked' build
run="$(new_run build)"
head -c 4096 /dev/urandom > "$run/engine-asset.zip"
shasum -a 256 "$run/engine-asset.zip" | awk '{print $1}' > "$run/build-id"
if "$WORK/93-build.sh" "$run" 2>"$WORK/err" && [ "$(cat "$run/gates/93-build.pass")" = "$(cat "$run/build-id")" ]; then
  pass "a build gate writes the build-id"
else
  fail "a build gate writes the build-id: $(cat "$WORK/err")"
fi
echo 0000000000000000000000000000000000000000000000000000000000000000 > "$run/build-id"
if "$WORK/93-build.sh" "$run" 2>"$WORK/err"; then
  fail "a build gate fails when the asset does not match build-id"
else
  grep -q 'does not match build-id' "$WORK/err" && pass "a build gate fails when the asset does not match build-id" || fail "mismatch reason: $(cat "$WORK/err")"
fi
[ ! -e "$run/gates/93-build.pass" ] && pass "a mismatched build leaves no stale pass file" || fail "a mismatched build leaves no stale pass file"
make_gate 94-swap '  head -c 4096 /dev/urandom > "$RUN_DIR/engine-asset.zip"' build
shasum -a 256 "$run/engine-asset.zip" | awk '{print $1}' > "$run/build-id"
if "$WORK/94-swap.sh" "$run" 2>"$WORK/err"; then
  fail "a build gate fails when the asset changes while it runs"
else
  grep -q 'after the gate ran' "$WORK/err" && pass "a build gate fails when the asset changes while it runs" || fail "swap reason: $(cat "$WORK/err")"
fi

for ssl in /usr/bin/openssl /opt/homebrew/bin/openssl; do
  [ -x "$ssl" ] || continue
  ca="$WORK/ca-$(basename "$(dirname "$(dirname "$ssl")")")"
  mkdir -p "$ca"
  "$ssl" req -x509 -newkey rsa:3072 -nodes -days 3650 -subj '/CN=Arc Alive Lab Test CA' \
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -keyout "$ca/ca.key" -out "$ca/ca.pem" >/dev/null 2>&1
  chmod 600 "$ca/ca.key"
  make_gate 95-mint '  mkdir -p "$GATE_STATE_DIR/leaf"
  mint_test_leaf "$GATE_STATE_DIR/leaf" "DNS:localhost,IP:127.0.0.1"'
  run="$(new_run "mint-$(basename "$ca")")"
  if ARC_OPENSSL="$ssl" ARC_TEST_CA_DIR="$ca" "$WORK/95-mint.sh" "$run" 2>"$WORK/err"; then
    pass "$ssl mints a leaf signed by the test CA"
  else
    fail "$ssl mints a leaf signed by the test CA: $(cat "$WORK/err")"
    continue
  fi
  leaf="$run/gates/leaf/cert.pem"
  text="$("$ssl" x509 -in "$leaf" -noout -text)"
  grep -q 'DNS:localhost, IP Address:127.0.0.1' <<< "$text" && pass "$ssl leaf has the localhost SANs" || fail "$ssl leaf has the localhost SANs"
  grep -q 'TLS Web Server Authentication' <<< "$text" && pass "$ssl leaf is for server auth" || fail "$ssl leaf is for server auth"
  grep -q 'CA:FALSE' <<< "$text" && pass "$ssl leaf is not a CA" || fail "$ssl leaf is not a CA"
  "$ssl" x509 -in "$leaf" -noout -checkend 86400 >/dev/null && ! "$ssl" x509 -in "$leaf" -noout -checkend 259200 >/dev/null &&
    pass "$ssl leaf expires between 1 and 3 days from now" || fail "$ssl leaf validity"
  [ "$(stat -f %Lp "$run/gates/leaf/key.pem")" = 600 ] && pass "$ssl leaf key is private" || fail "$ssl leaf key mode $(stat -f %Lp "$run/gates/leaf/key.pem")"
  if security verify-cert -q -L -p ssl -n localhost -c "$leaf" -c "$ca/ca.pem" -r "$ca/ca.pem" >/dev/null 2>&1; then
    pass "$ssl leaf passes Apple's SSL policy with the test CA as anchor"
  else
    fail "$ssl leaf passes Apple's SSL policy with the test CA as anchor"
  fi
  if security verify-cert -q -L -p ssl -n localhost -c "$leaf" -c "$ca/ca.pem" >/dev/null 2>&1; then
    fail "$ssl leaf is rejected when the test CA is not trusted"
  else
    pass "$ssl leaf is rejected when the test CA is not trusted"
  fi
  if security verify-cert -q -L -p ssl -n example.com -c "$leaf" -c "$ca/ca.pem" -r "$ca/ca.pem" >/dev/null 2>&1; then
    fail "$ssl leaf is rejected for another host name"
  else
    pass "$ssl leaf is rejected for another host name"
  fi
  if [ ! -e "$run/gates/leaf/.ca-work" ]; then pass "$ssl CA scratch files are removed"; else fail "$ssl CA scratch files are removed"; fi
done

ca="$WORK/ca-loose"
mkdir -p "$ca"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj '/CN=loose' -addext 'basicConstraints=critical,CA:TRUE' \
  -keyout "$ca/ca.key" -out "$ca/ca.pem" >/dev/null 2>&1
chmod 644 "$ca/ca.key"
run="$(new_run loose)"
if ARC_TEST_CA_DIR="$ca" "$WORK/95-mint.sh" "$run" 2>"$WORK/err"; then
  fail "a group-readable CA key is refused"
else
  grep -q 'must not be readable by group or others' "$WORK/err" && pass "a group-readable CA key is refused" || fail "loose key reason: $(cat "$WORK/err")"
fi
run="$(new_run missing)"
if ARC_TEST_CA_DIR="$WORK/no-ca" "$WORK/95-mint.sh" "$run" 2>"$WORK/err"; then
  fail "a missing CA fails"
else
  grep -q 'test CA missing' "$WORK/err" && pass "a missing CA fails with \"test CA missing\"" || fail "missing CA reason: $(cat "$WORK/err")"
fi
[ ! -e "$WORK/no-ca" ] && pass "a missing CA is not generated" || fail "a missing CA is not generated"

sed '/^gate_finish /d; /^gate_init /d; /^\. /d' "$ROOT/autorelease/gates/30-vm-update.sh" > "$WORK/vm-update-functions.sh"
runtime_manifest() {
  python3 - "$1" "$2" <<'PY'
import base64, json, sys
payload = {'release': {'runtime': json.loads(sys.argv[2])}, 'runtimes': [{'serial': 7}, {'serial': 6}, {'serial': 5}]}
json.dump({'payload': base64.b64encode(json.dumps(payload).encode()).decode()}, open(sys.argv[1], 'w'))
PY
}
make_gate 96-vm-update '  . "$VM_UPDATE_FUNCTIONS"
  VM_WORK="$GATE_WORK"
  start_vm_server() { :; }
  sleep() { :; }
  run_bounded() { shift; "$@"; }
  vm_ssh() {
    case "$1" in
      "/usr/bin/open "*|"kill -0 "*|"lsof "*) ;;
      pgrep*) echo 4242 ;;
      *) bash -c "${1//\/Users\/Shared\/Arc Alive/$FAKE_STORE}" ;;
    esac
  }
  PUBLISHED_RUNTIME="$(published_release_runtime "$FAKE_MANIFEST")"
  run_candidate_update'
export VM_UPDATE_FUNCTIONS="$WORK/vm-update-functions.sh"
export FAKE_STORE FAKE_MANIFEST="$WORK/runtime-manifest.json"
vm_update_case() {
  local name="$1" runtime="$2" installed="$3" result="$4" activated="$5" reason="$6" resources
  FAKE_STORE="$WORK/store-$name"
  resources="$FAKE_STORE/Active/ArcCore.framework/Versions/A/Resources"
  mkdir -p "$resources" "$FAKE_STORE/Runtimes"
  /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $activated" "$resources/Info.plist" >/dev/null
  if [ -n "$installed" ]; then
    mkdir -p "$FAKE_STORE/Runtimes/$installed/bin"
    cat > "$FAKE_STORE/Runtimes/$installed/bin/arc-alive-update" <<EOF
#!/bin/bash
case "\$1" in
  check) echo '{"result":"$result","release_id":"159.0.8154.40-gate"}' ;;
  activate) echo '{"result":"activated","release_id":"159.0.8154.40-gate"}' ;;
esac
EOF
    chmod +x "$FAKE_STORE/Runtimes/$installed/bin/arc-alive-update"
  fi
  runtime_manifest "$FAKE_MANIFEST" "$runtime"
  run="$(new_run "vm-update-$name")"
  if "$WORK/96-vm-update.sh" "$run" 2>"$WORK/err"; then
    [ -z "$reason" ] && pass "gate 30: $name" || fail "gate 30: $name: passed"
  elif [ -n "$reason" ] && grep -qF "$reason" "$WORK/err"; then
    pass "gate 30: $name"
  else
    fail "gate 30: $name: $(cat "$WORK/err")"
  fi
}
vm_update_case "runtime 6 passes" 6 6 staged 159.0.8154.40 ""
vm_update_case "a later runtime passes" 7 7 staged 159.0.8154.40 ""
vm_update_case "an older installed runtime fails" 6 5 staged 159.0.8154.40 "installed updater binary missing in VM: /Users/Shared/Arc Alive/Runtimes/6/"
vm_update_case "a newer installed runtime fails" 6 7 staged 159.0.8154.40 "installed updater binary missing in VM: /Users/Shared/Arc Alive/Runtimes/6/"
vm_update_case "a missing updater fails" 6 "" staged 159.0.8154.40 "installed updater binary missing in VM: /Users/Shared/Arc Alive/Runtimes/6/"
vm_update_case "an update that is not staged fails" 6 6 no_update 159.0.8154.40 "updater did not stage the candidate"
vm_update_case "an engine that does not change fails" 6 6 staged 159.0.8154.34 "activated engine is 159.0.8154.34, expected 159.0.8154.40"
vm_update_case "a malformed manifest runtime fails" '"*"' 6 staged 159.0.8154.40 "invalid release runtime"

tree="$WORK/tree"
mkdir -p "$tree/engine/chromium-patches" "$tree/chromium/src/third/dep"
git_q() { git -c user.name=t -c user.email=t@example.invalid "$@" >/dev/null 2>&1; }
(cd "$tree/chromium/src" && git init -q && printf 'a\nb\nc\nd\ne\nf\ng\n' > file.txt && echo x > other.txt && echo '/third/' > .gitignore && git_q add . && git_q commit -m base)
(cd "$tree/chromium/src/third/dep" && git init -q && echo y > dep.txt && git_q add . && git_q commit -m dep)
printf "entries = {\n  'src': 'https://example.invalid/src.git',\n  'src/third/dep': 'https://example.invalid/dep.git@abc',\n  'src/x:gcs': 'gs://bucket/x',\n}\n" > "$tree/chromium/.gclient_entries"
(cd "$tree/chromium/src" && sed -i '' 's/^b$/B/' file.txt && git diff > "$tree/engine/chromium-patches/0001-first.patch" &&
  git_q commit -am tmp && sed -i '' 's/^f$/F/' file.txt && git diff > "$tree/engine/chromium-patches/0002-second.patch" &&
  git reset -q --soft HEAD~1 && git reset -q)
(cd "$tree/engine" && git init -q && echo '.local/' > .gitignore && git_q add . && git_q commit -m engine)
tree_check() { python3 -B "$ROOT/autorelease/gates/chromium_tree.py" --engine "$tree/engine" --chromium "$tree/chromium/src"; }
if out="$(tree_check)"; then pass "two patches on one file verify against HEAD plus both"; else fail "two patches on one file: $out"; fi
touch "$tree/chromium/src/.DS_Store" "$tree/chromium/src/._file.txt" "$tree/engine/.DS_Store"
mkdir -p "$tree/chromium/src/newdir" && touch "$tree/chromium/src/newdir/.DS_Store"
if out="$(tree_check)" && grep -q 'removed 4 Finder artifacts' <<< "$out"; then pass "Finder artifacts are ignored and removed"; else fail "Finder artifacts: $out"; fi
[ ! -e "$tree/chromium/src/.DS_Store" ] && [ ! -e "$tree/chromium/src/._file.txt" ] && [ ! -e "$tree/engine/.DS_Store" ] &&
  pass "Finder artifacts are gone from both trees" || fail "Finder artifacts are gone from both trees"
touch "$tree/chromium/src/Icon.png"
if out="$(tree_check)"; then fail "other untracked files still fail"; else grep -q 'untracked files in .*: Icon.png' <<< "$out" && pass "other untracked files still fail" || fail "untracked reason: $out"; fi
rm "$tree/chromium/src/Icon.png"
echo z >> "$tree/chromium/src/third/dep/dep.txt"
if out="$(tree_check)"; then fail "a tracked change in an unpatched DEPS repository fails"; else grep -q 'changes outside the patch set in .*dep: dep.txt' <<< "$out" && pass "a tracked change in an unpatched DEPS repository fails" || fail "DEPS reason: $out"; fi
(cd "$tree/chromium/src/third/dep" && git checkout -q dep.txt)
sed -i '' 's/^F$/f/' "$tree/chromium/src/file.txt"
if out="$(tree_check)"; then fail "a missing second patch fails"; else grep -q 'differs from HEAD plus the committed patches: file.txt' <<< "$out" && pass "a missing second patch fails" || fail "second patch reason: $out"; fi

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failure(s)"; exit 1; }
echo "all autorelease gate library tests passed"
