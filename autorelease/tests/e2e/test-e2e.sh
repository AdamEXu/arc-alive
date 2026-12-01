#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
REAL_HOME="$HOME"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/arc-autorelease-e2e.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
KEEP="${ARC_E2E_KEEP:-0}"
cleanup() {
  status=$?
  if [[ "$status" == 0 && "$KEEP" != 1 ]]; then
    rm -rf "$WORK"
  else
    echo "e2e files kept at $WORK" >&2
  fi
}
trap cleanup EXIT

if [[ ! -f "$REAL_HOME/.arc-alive-release/release.ed25519.json" || ! -f "$REAL_HOME/.arc-alive-release/delegation.json" ]]; then
  echo "release keys are missing under $REAL_HOME/.arc-alive-release" >&2
  exit 1
fi

failures=0
passes=0
pass() { passes=$((passes + 1)); printf 'ok    %s\n' "$1"; }
fail() { failures=$((failures + 1)); printf 'FAIL  %s\n' "$1"; }
check() {
  local name="$1"
  shift
  if "$@"; then pass "$name"; else fail "$name"; fi
}

P="$WORK/pipeline/autorelease"
CTL="$WORK/ctl"
STATE="$WORK/state"
VERSION=""
LIVE=""
HASH=0123456789abcdef0123456789abcdef01234567
mkdir -p "$WORK/pipeline" "$CTL" "$WORK/home/.local/bin" "$WORK/tmp" "$WORK/bin" "$WORK/arc-binaries"
cp -R "$ROOT/autorelease" "$P"
rm -rf "$P/tests"

export HOME="$WORK/home"
export PATH="$WORK/bin:$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export ARC_CONFIG="$WORK/no-config.env"
export ARC_T9="$WORK/T9"
export ARC_ENGINE_REPO="$WORK/T9/projects/arc-alive-release"
export ARC_CHROMIUM_SRC="$WORK/T9/chromium-release/src"
export ARC_OWNER_ENGINE_REPO="$WORK/T9/owner/arc-alive"
export ARC_OWNER_CHROMIUM_SRC="$WORK/T9/owner/chromium/src"
export ARC_DIST_REPO="$WORK/dist"
export ARC_STATE_DIR="$STATE"
export ARC_NOTIFY_DRY_RUN=1
export ARC_NOTIFY_LOG="$WORK/notify.log"
export ARC_LIVE_MANIFEST_URL="file://$WORK/live.json"
export ARC_CHROME_RELEASES_URL="file://$WORK/releases.json"
export ARC_ENGINE_ORIGIN_OVERRIDE="$WORK/engine-remote.git"
export ARC_MIN_T9_FREE_GB=1
export ARC_MIN_ROOT_FREE_GB=1
export ARC_ARC_BINARIES="$WORK/arc-binaries"
export ARC_ARC_ARCHIVE="$WORK/no-arc-archive"
export ARC_SIGN_KEYCHAIN="$REAL_HOME/Library/Keychains/login.keychain-db"
export ARC_SIGN_KEYCHAIN_PASS_FILE="$WORK/signing-password"
export ARC_RELEASE_KEY_DIR="$REAL_HOME/.arc-alive-release"
export ARC_SKIP_TOKEN_CHECK=1
export ARC_SKIP_WATCHDOG_CHECK=1
export ARC_VERIFY_TIMEOUT=30
export ARC_VERIFY_INTERVAL=1
export ARC_WORKFLOW_TIMEOUT=30
export TMPDIR="$WORK/tmp"
export CTL
export FAKE_GITHUB_STATE="$WORK/github.json"
export FAKE_GITHUB_ORIGIN="$WORK/origin.git"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
identity_lines="$(security find-identity -p codesigning -v "$ARC_SIGN_KEYCHAIN" 2>/dev/null || true)"
cert_line="$(printf '%s\n' "$identity_lines" | awk '/"Arc Alive Release Signing"/ { print; exit }')"
if [[ -z "$cert_line" ]]; then
  cert_line="$(printf '%s\n' "$identity_lines" | awk '/^ *[0-9]+\)/ { print; exit }')"
fi
if [[ -z "$cert_line" ]]; then
  echo "no codesigning identity is available for the package step" >&2
  exit 1
fi
ARC_SIGN_IDENTITY="$(printf '%s\n' "$cert_line" | sed -E 's/^[^\"]+\"([^\"]+)\".*$/\1/')"
export ARC_SIGN_IDENTITY
: > "$WORK/notify.log"
printf 'test-password\n' > "$ARC_SIGN_KEYCHAIN_PASS_FILE"

mkdir -p "$WORK/bin/ghbin" "$WORK/bin/curlbin"
cp "$ROOT/autorelease/tests/publish/fake-github.py" "$WORK/bin/ghbin/gh"
cp "$ROOT/autorelease/tests/publish/fake-github.py" "$WORK/bin/curlbin/curl"
cat > "$WORK/bin/gh" <<'SH'
#!/bin/bash
case "${1:-} ${2:-}" in
  "variable set"|"workflow enable"|"auth status") exit 0 ;;
esac
exec "$(dirname "$0")/ghbin/gh" "$@"
SH
cat > "$WORK/bin/curl" <<'SH'
#!/bin/bash
orig=("$@")
out=""
url=""
while (($#)); do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    file://*|http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ "$url" == file://* ]]; then
  path="${url#file://}"
  path="${path%%\?*}"
  if [[ -n "$out" ]]; then
    cat "$path" > "$out"
  else
    cat "$path"
  fi
  exit $?
fi
exec "$(dirname "$0")/curlbin/curl" "${orig[@]}"
SH
cat > "$WORK/bin/codesign" <<'SH'
#!/bin/bash
exit 0
SH
cat > "$WORK/bin/pmset" <<'SH'
#!/bin/bash
echo "Now drawing from 'AC Power'"
SH
cat > "$HOME/.local/bin/claude" <<'SH'
#!/bin/bash
echo '{"type":"result","is_error":false,"result":"OK"}'
SH
chmod +x "$WORK/bin/gh" "$WORK/bin/curl" "$WORK/bin/codesign" "$WORK/bin/pmset" "$WORK/bin/ghbin/gh" "$WORK/bin/curlbin/curl" "$HOME/.local/bin/claude"
mkdir -p "$HOME/.local/bin/ghbin" "$HOME/.local/bin/curlbin"
cp "$WORK/bin/gh" "$WORK/bin/curl" "$WORK/bin/codesign" "$WORK/bin/pmset" "$HOME/.local/bin/"
cp "$WORK/bin/ghbin/gh" "$HOME/.local/bin/ghbin/gh"
cp "$WORK/bin/curlbin/curl" "$HOME/.local/bin/curlbin/curl"

echo "preparing the local distribution origin"
seed="$WORK/dist-seed"
mkdir -p "$seed"
rsync -a --exclude .git --exclude autorelease "$ROOT/" "$seed/"
python3 - "$seed/known-releases.txt" "$WORK/arc-binaries" <<'PY'
import hashlib, os, sys
known_path, outdir = sys.argv[1:]
rows = []
for index, build in enumerate((89123, 89666, 90280, 90370, 90755, 90936, 91305, 91404, 91442, 91540), 1):
    data = f"fake Arc binary {build}\n".encode()
    path = os.path.join(outdir, f"Arc-{build}")
    with open(path, "wb") as handle:
        handle.write(data)
    os.chmod(path, 0o755)
    rows.append(f"1.{170 + index}.0 {build} {hashlib.sha256(data).hexdigest()}\n")
with open(known_path, "w") as handle:
    handle.writelines(rows)
PY
git -C "$seed" init -q -b main
git -C "$seed" add -A
git -C "$seed" commit -qm "Seed distribution test repository"
git init -q --bare -b main "$WORK/origin.git"
git -C "$seed" remote add origin "$WORK/origin.git"
git -C "$seed" push -q origin main
git clone -q "$WORK/origin.git" "$ARC_DIST_REPO"

LIVE="$(jq -r '.release.engine as $e | .engines[] | select(.serial == $e) | .chromium' "$ARC_DIST_REPO/docs/update/v1/stable.payload.json")"
ENGINE_BRANCH="chromium-${LIVE%%.*}-stable"
RELEASE_BRANCH="release-${LIVE%%.*}"
IFS=. read -r vmaj vmin vpatch vbuild <<< "$LIVE"
VERSION="$vmaj.$vmin.$vpatch.$((vbuild + 1))"
RUN="$STATE/runs/$VERSION"
cp "$ARC_DIST_REPO/docs/update/v1/stable.json" "$WORK/live.json"
jq -n --arg v "$VERSION" --arg prev "$LIVE" --arg h "$HASH" \
  '[{version:$v, previous_version:$prev, milestone:($v|split(".")[0]|tonumber), hashes:{chromium:$h}, time:1764547200000}]' > "$WORK/releases.json"

echo "preparing the release engine tree"
git init -q --bare -b main "$WORK/engine-remote.git"
engine_seed="$WORK/engine-seed"
mkdir -p "$engine_seed/scripts"
printf '%s\n' "$LIVE" > "$engine_seed/CHROMIUM_TAG"
printf 'out/\nscripts/env.local.sh\n' > "$engine_seed/.gitignore"
cat > "$engine_seed/scripts/update_chromium.sh" <<'SH'
#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
v="$1"
printf '%s\n' "$v" > "$root/CHROMIUM_TAG"
python3 - "$root/out/dist/ArcCore.framework" "$v" <<'PY'
import os, plistlib, sys
framework, version = sys.argv[1:]
resources = os.path.join(framework, "Versions", "A", "Resources")
os.makedirs(resources, exist_ok=True)
with open(os.path.join(resources, "Info.plist"), "wb") as handle:
    plistlib.dump({"CFBundleShortVersionString": version, "CFBundleVersion": version}, handle)
with open(os.path.join(framework, "Versions", "A", "ArcCore"), "wb") as handle:
    handle.write(b"fake ArcCore\n")
PY
printf 'target=%s\nsteps=sync env patches build_official package_official check_official\ncomplete=now\n' "$v" > "$root/out-update-state.tmp"
mkdir -p "$root/out/update"
mv "$root/out-update-state.tmp" "$root/out/update/state"
SH
chmod +x "$engine_seed/scripts/update_chromium.sh"
git -C "$engine_seed" init -q -b "$ENGINE_BRANCH"
git -C "$engine_seed" add -A
git -C "$engine_seed" commit -qm "Seed engine"
git -C "$engine_seed" remote add origin "$WORK/engine-remote.git"
git -C "$engine_seed" push -q origin "$ENGINE_BRANCH"
mkdir -p "$WORK/T9/projects" "$ARC_CHROMIUM_SRC" "$WORK/T9/owner/arc-alive" "$WORK/T9/owner/chromium/src"
git clone -q -b "$ENGINE_BRANCH" "$WORK/engine-remote.git" "$ARC_ENGINE_REPO"
git -C "$ARC_ENGINE_REPO" checkout -q -b "$RELEASE_BRANCH" --track "origin/$ENGINE_BRANCH"
printf 'CHROMIUM_SRC=%s\n' "$ARC_CHROMIUM_SRC" > "$ARC_ENGINE_REPO/scripts/env.local.sh"

real_xcode=""
for candidate in /Volumes/T9/Xcode-26.3.app/Contents/Developer /Applications/Xcode*.app/Contents/Developer "$(xcode-select -p)"; do
  if [[ -f "$candidate/../Info.plist" ]]; then real_xcode="$candidate"; break; fi
done
[[ -n "$real_xcode" ]] || real_xcode="$(xcode-select -p)"
export ARC_DEVELOPER_DIR="$real_xcode"

echo "preparing gates and the scoped package stub"
rm -f "$P"/gates/[0-9]*.sh
cat > "$P/gates/10-pre-one.sh" <<'SH'
#!/bin/bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"
main() {
  echo "10-pre-one" >> "$CTL/gate-order"
}
gate_finish main pre
SH
cat > "$P/gates/11-pre-two.sh" <<'SH'
#!/bin/bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"
main() {
  echo "11-pre-two" >> "$CTL/gate-order"
}
gate_finish main pre
SH
cp "$ARC_DIST_REPO/scripts/make-engine-asset.sh" "$CTL/real-make-engine-asset.sh"
cat > "$P/gates/20-post-one.sh" <<'SH'
#!/bin/bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"
main() {
  echo "20-post-one" >> "$CTL/gate-order"
  if [[ -f "$CTL/restore-packager" ]]; then
    cp "$CTL/real-make-engine-asset.sh" "$ARC_DIST_REPO/scripts/make-engine-asset.sh"
    chmod +x "$ARC_DIST_REPO/scripts/make-engine-asset.sh"
    rm -f "$CTL/restore-packager"
  fi
  if [[ -f "$CTL/drop-pre-pass-armed" ]]; then
    rm -f "$RUN_DIR/gates/10-pre-one.pass"
    rm -f "$CTL/drop-pre-pass-armed"
    touch "$CTL/dropped-pre-pass"
  fi
}
gate_finish main build
SH
cat > "$P/gates/21-post-two.sh" <<'SH'
#!/bin/bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"
main() {
  echo "21-post-two" >> "$CTL/gate-order"
}
gate_finish main build
SH
printf '10-pre-one\n11-pre-two\n20-post-one\n21-post-two\n' > "$P/gates/REQUIRED"
chmod +x "$P"/gates/*.sh

cat > "$ARC_DIST_REPO/scripts/make-engine-asset.sh" <<'PY'
#!/usr/bin/env python3
import hashlib, json, os, sys, zipfile
args = sys.argv[1:]
def values(name):
    found = []
    for index, value in enumerate(args[:-1]):
        if value == name:
            found.append(args[index + 1])
    return found
def value(name):
    items = values(name)
    if not items:
        raise SystemExit(f"missing {name}")
    return items[-1]
outdir = value("--output-dir")
name = value("--name")
serial = int(value("--serial"))
chromium = value("--chromium")
cert = value("--cert-sha1")
asset_name = f"ArcCore-{name}-arm64.zip"
os.makedirs(outdir, exist_ok=True)
asset = os.path.join(outdir, asset_name)
contents = b"fake signed ArcCore framework\n"
with zipfile.ZipFile(asset, "w", zipfile.ZIP_DEFLATED) as zf:
    info = zipfile.ZipInfo("ArcCore.framework/Versions/A/ArcCore", (2026, 1, 1, 0, 0, 0))
    info.external_attr = 0o100755 << 16
    zf.writestr(info, contents)
data = open(asset, "rb").read()
sha = hashlib.sha256(data).hexdigest()
builds = []
for binary in values("--arc-binary"):
    base = os.path.basename(binary)
    if base.startswith("Arc-"):
        builds.append(int(base[4:]))
same = []
for item in values("--same-profile-as"):
    same.extend(int(x) for x in item.split(",") if x)
metadata = {
    "serial": serial,
    "name": name,
    "chromium": chromium,
    "arch": ["arm64"],
    "min_macos": "12.0",
    "requires": {"runtime_min": 1, "shell_formats": [2], "arc_builds": builds},
    "same_profile_as": same,
    "external_framework": True,
    "asset": {
        "format": "zip",
        "size": len(data),
        "sha256": sha,
        "unpacked_size": len(contents),
        "tree_sha256": hashlib.sha256(b"fake tree").hexdigest(),
        "signer": {"kind": "self-signed", "cert_sha1": cert},
    },
}
with open(os.path.join(outdir, "engine.json"), "w") as handle:
    json.dump(metadata, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
chmod +x "$ARC_DIST_REPO/scripts/make-engine-asset.sh"
touch "$CTL/restore-packager" "$CTL/drop-pre-pass-armed"

run_state() { sed -n "s/^$1=//p" "$RUN/state" 2>/dev/null | tail -1; }
wait_run_end() {
  local _
  for _ in $(seq 1 1200); do
    if [[ ! -d "$STATE/run.lock" ]] && [[ "$(run_state status)" =~ ^(done|failed|superseded)$ ]]; then
      return 0
    fi
    sleep 0.5
  done
  echo "run did not finish" >&2
  cat "$RUN/state" >&2 2>/dev/null || true
  return 1
}
origin_engine() {
  git -C "$WORK/origin.git" show "main:docs/update/v1/$1.payload.json" | jq -r '.release.engine'
}
count_lines() { [[ -f "$1" ]] && wc -l < "$1" | tr -d ' ' || echo 0; }

echo "running the end-to-end pipeline"
"$P/poll.sh" > "$WORK/poll.out" 2> "$WORK/poll.err"
check "poll detected the same-milestone Chrome update" grep -q "launched run for Chromium $VERSION" "$WORK/poll.out"
wait_run_end || true
check "first run reached publish" test "$(run_state failed_step)" = "publish"
check "publish refused the missing required gate" bash -c 'grep -q "required gate 10-pre-one has no pass file" "$1/logs/publish.log"' _ "$RUN"
check "the gate was deleted inside a real post-build gate" test -e "$CTL/dropped-pre-pass"
check "publish refusal is urgent" grep -q $'^urgent\tArc Alive autorelease failed at publish' "$WORK/notify.log"
check "packager stub was restored before publish" cmp -s "$CTL/real-make-engine-asset.sh" "$ARC_DIST_REPO/scripts/make-engine-asset.sh"

"$P/run.sh" "$VERSION" > "$WORK/retry.out" 2>&1 || true
check "retry with every required gate passed finishes done" test "$(run_state status)" = "done"
check "every step completed in pipeline order" test "$(run_state completed_steps)" = "target build engine_commit package prebuild_gates postbuild_gates publish engine_push"
check "pre-build gates ran before the build and again after commit" test "$(grep -c '^10-pre-one$' "$CTL/gate-order")" -ge 2
check "both post-build gates reran on retry" bash -c 'test "$(grep -c "^20-post-one$" "$1")" = 2 && test "$(grep -c "^21-post-two$" "$1")" = 2' _ "$CTL/gate-order"
check "stable targets the new engine" bash -c 'test "$(jq -r .engine_serial "$1/release.json")" = "$(git -C "$2" show main:docs/update/v1/stable.payload.json | jq -r .release.engine)"' _ "$RUN" "$WORK/origin.git"
check "beta targets the new engine" bash -c 'test "$(jq -r .engine_serial "$1/release.json")" = "$(git -C "$2" show main:docs/update/v1/beta.payload.json | jq -r .release.engine)"' _ "$RUN" "$WORK/origin.git"
check "GitHub release is immutable and carries one asset" bash -c 'serial="$(jq -r .engine_serial "$1/release.json")"; test "$(jq -r --arg tag "engine-$serial" ".releases[] | select(.tag_name == \$tag) | \"\(.draft) \(.immutable) \(.assets | length)\"" "$2")" = "false true 1"' _ "$RUN" "$FAKE_GITHUB_STATE"
check "publish result is recorded" bash -c 'test "$(jq -r .status "$1/publish-result.json")" = ok' _ "$RUN"
check "engine branch was pushed" bash -c 'git --git-dir="$1" log -1 --format=%s "$3" | grep -qx "Target Chromium $2"' _ "$WORK/engine-remote.git" "$VERSION" "$ENGINE_BRANCH"
check "final publication notification is dry-run only" grep -q $'^default\tArc Alive .* published' "$WORK/notify.log"

echo
echo "$passes passed, $failures failed"
[[ "$failures" == 0 ]]
