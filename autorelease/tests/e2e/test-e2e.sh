#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
REAL_HOME="$HOME"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/arc-autorelease-e2e.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
KEEP="${ARC_E2E_KEEP:-0}"
cleanup() {
  local status=$?
  pkill -f "$WORK/pipeline/autorelease/run.sh" 2>/dev/null || true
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
STUBS="$WORK/home/.local/bin"
HASH=0123456789abcdef0123456789abcdef01234567
mkdir -p "$WORK/pipeline" "$CTL" "$STUBS" "$WORK/tmp" "$WORK/arc-binaries"
cp -R "$ROOT/autorelease" "$P"
rm -rf "$P/tests"

export HOME="$WORK/home"
export PATH="$STUBS:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export ARC_CONFIG="$WORK/no-config.env"
export ARC_T9="$WORK/T9"
export ARC_ENGINE_REPO="$WORK/T9/projects/arc-alive-release"
export ARC_CHROMIUM_SRC="$WORK/T9/chromium-release/src"
export ARC_OWNER_ENGINE_REPO="$WORK/T9/owner/arc-alive"
export ARC_OWNER_CHROMIUM_SRC="$WORK/T9/owner/chromium/src"
export ARC_DIST_REPO="$WORK/dist"
export ARC_STATE_DIR="$STATE"
export ARC_NTFY_TOPIC=arc-e2e-topic
export ARC_LIVE_MANIFEST_URL="file://$WORK/live.json"
export ARC_CHROME_RELEASES_URL="file://$WORK/releases.json"
export ARC_ENGINE_ORIGIN_OVERRIDE="$WORK/engine-remote.git"
export ARC_MIN_T9_FREE_GB=1
export ARC_MIN_ROOT_FREE_GB=1
export ARC_ARC_BINARIES="$WORK/arc-binaries"
export ARC_ARC_ARCHIVE="$WORK/no-arc-archive"
export ARC_SIGN_KEYCHAIN="$WORK/signing.keychain-db"
export ARC_SIGN_KEYCHAIN_PASS_FILE="$WORK/signing-password"
export ARC_SIGN_IDENTITY="Arc Alive Release Signing"
export ARC_RELEASE_KEY_DIR="$REAL_HOME/.arc-alive-release"
export ARC_SKIP_WATCHDOG_CHECK=1
export ARC_VERIFY_TIMEOUT=30
export ARC_VERIFY_INTERVAL=1
export ARC_WORKFLOW_TIMEOUT=30
export TMPDIR="$WORK/tmp"
export CTL
export FAKE_GITHUB_STATE="$WORK/github.json"
export FAKE_GITHUB_ORIGIN="$WORK/origin.git"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
printf 'test-password\n' > "$ARC_SIGN_KEYCHAIN_PASS_FILE"
: > "$ARC_SIGN_KEYCHAIN"
: > "$CTL/ntfy.log"

mkdir -p "$STUBS/fake"
cp "$ROOT/autorelease/tests/publish/fake-github.py" "$STUBS/fake/gh"
cp "$ROOT/autorelease/tests/publish/fake-github.py" "$STUBS/fake/curl"
cat > "$STUBS/gh" <<'SH'
#!/bin/bash
echo "$*" >> "$CTL/gh-calls"
case "${1:-} ${2:-}" in
  "variable set"|"workflow enable"|"auth status") exit 0 ;;
esac
exec "$(dirname "$0")/fake/gh" "$@"
SH
cat > "$STUBS/curl" <<'SH'
#!/bin/bash
orig=("$@")
out=""
url=""
title=""
priority=""
data=""
while (($#)); do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -H)
      case "$2" in
        Title:*) title="${2#Title: }" ;;
        Priority:*) priority="${2#Priority: }" ;;
      esac
      shift 2
      ;;
    --data-binary|-d) data="$2"; shift 2 ;;
    file://*|http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
case "$url" in
  https://ntfy.sh/*)
    body="$data"
    [[ "$data" == @- ]] && body="$(cat)"
    printf '%s\t%s\t%s\t%s\n' "${url#https://ntfy.sh/}" "$priority" "$title" "$(printf '%s' "$body" | tr '\n\t' '  ')" >> "$CTL/ntfy.log"
    exit 0
    ;;
  file://*)
    path="${url#file://}"
    path="${path%%\?*}"
    if [[ -n "$out" ]]; then cat "$path" > "$out"; else cat "$path"; fi
    exit $?
    ;;
esac
exec "$(dirname "$0")/fake/curl" "${orig[@]}"
SH
cat > "$STUBS/security" <<'SH'
#!/bin/bash
case "${1:-}" in
  find-identity) echo '  1) 0123456789abcdef0123456789abcdef01234567 "Arc Alive Release Signing"' ;;
esac
exit 0
SH
cat > "$STUBS/codesign" <<'SH'
#!/bin/bash
exit 0
SH
cat > "$STUBS/pmset" <<'SH'
#!/bin/bash
echo "Now drawing from 'AC Power'"
SH
cat > "$STUBS/claude" <<'SH'
#!/bin/bash
echo "$*" >> "$CTL/claude-calls"
case " $* " in
  *" --output-format json "*) echo '{"type":"result","is_error":false,"result":"OK"}' ;;
  *) touch "$CTL/fixed"; echo "fixed the patch conflict" ;;
esac
SH
mkdir -p "$HOME/.t3/bin"
cat > "$HOME/.t3/bin/t3" <<'SH'
#!/bin/bash
printf '%s|%s\n' "$PWD" "$*" >> "$CTL/t3-calls"
case "$1 $2" in
  "thread list") echo '[]'; exit 0 ;;
  "thread start") ;;
  *) exit 0 ;;
esac
cat > "$CTL/t3-brief"
touch "$CTL/fixed"
echo '{"threadId":"thr-e2e-1","runId":"run-1","status":"completed","reply":"fixed the patch conflict","error":null}'
SH
chmod +x "$STUBS"/* "$STUBS"/fake/* "$HOME/.t3/bin/t3"

echo "preparing the local distribution origin"
seed="$WORK/dist-seed"
mkdir -p "$seed"
rsync -a --exclude .git --exclude autorelease "$ROOT/" "$seed/"
python3 - "$seed/known-releases.txt" "$WORK/arc-binaries" <<'PY'
import hashlib, os, sys
known_path, outdir = sys.argv[1:]
rows = []
for index, build in enumerate((89123, 89666, 90280, 90370, 90755, 90936, 91305, 91404, 91442, 91540, 91669, 92241, 93916), 1):
    data = f"fake Arc binary {build}\n".encode()
    path = os.path.join(outdir, f"Arc-{build}")
    with open(path, "wb") as handle:
        handle.write(data)
    os.chmod(path, 0o755)
    rows.append(f"1.{170 + index}.0 {build} {hashlib.sha256(data).hexdigest()}\n")
with open(known_path, "w") as handle:
    handle.writelines(rows)
PY
cat > "$seed/scripts/make-engine-asset.sh" <<'PY'
#!/usr/bin/env python3
import hashlib, json, os, sys, zipfile
args = sys.argv[1:]
def values(name):
    return [args[i + 1] for i, value in enumerate(args[:-1]) if value == name]
def value(name):
    items = values(name)
    if not items:
        raise SystemExit(f"missing {name}")
    return items[-1]
outdir = value("--output-dir")
name = value("--name")
asset = os.path.join(outdir, f"ArcCore-{name}-arm64.zip")
contents = b"fake signed ArcCore framework\n"
os.makedirs(outdir, exist_ok=True)
with zipfile.ZipFile(asset, "w", zipfile.ZIP_DEFLATED) as zf:
    info = zipfile.ZipInfo("ArcCore.framework/Versions/A/ArcCore", (2026, 1, 1, 0, 0, 0))
    info.external_attr = 0o100755 << 16
    zf.writestr(info, contents)
data = open(asset, "rb").read()
same = [int(x) for item in values("--same-profile-as") for x in item.split(",") if x]
metadata = {
    "serial": int(value("--serial")),
    "name": name,
    "chromium": value("--chromium"),
    "arch": ["arm64"],
    "min_macos": "12.0",
    "requires": {"runtime_min": 1, "shell_formats": [2], "arc_builds": [int(os.path.basename(b)[4:]) for b in values("--arc-binary")]},
    "same_profile_as": same,
    "external_framework": True,
    "asset": {
        "format": "zip",
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "unpacked_size": len(contents),
        "tree_sha256": hashlib.sha256(b"fake tree").hexdigest(),
        "signer": {"kind": "self-signed", "cert_sha1": value("--cert-sha1")},
    },
}
with open(os.path.join(outdir, "engine.json"), "w") as handle:
    json.dump(metadata, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
chmod +x "$seed/scripts/make-engine-asset.sh"
git -C "$seed" init -q -b main
git -C "$seed" add -A
git -C "$seed" commit -qm "Seed distribution test repository"
git init -q --bare -b main "$WORK/origin.git"
git -C "$seed" remote add origin "$WORK/origin.git"
git -C "$seed" push -q origin main
pages="$WORK/pages-seed"
mkdir -p "$pages"
cp -R "$seed/docs/." "$pages/"
git -C "$pages" init -q -b pages
git -C "$pages" add -A
git -C "$pages" commit -qm "Seed published pages"
git -C "$pages" push -q "$WORK/origin.git" pages
git clone -q "$WORK/origin.git" "$ARC_DIST_REPO"

LIVE="$(jq -r '.release.engine as $e | .engines[] | select(.serial == $e) | .chromium' "$ARC_DIST_REPO/docs/update/v1/stable.payload.json")"
MILESTONE="${LIVE%%.*}"
ENGINE_BRANCH="chromium-$MILESTONE-stable"
IFS=. read -r vmaj vmin vpatch vbuild <<< "$LIVE"
VERSION="$vmaj.$vmin.$vpatch.$((vbuild + 1))"
NEXT_MILESTONE_VERSION="$((vmaj + 1)).0.$((vpatch + 100)).10"
RUN="$STATE/runs/$VERSION"
cp "$ARC_DIST_REPO/docs/update/v1/stable.json" "$WORK/live.json"

write_releases() {
  jq -n --arg v "$1" --arg prev "$2" --arg h "$HASH" \
    '[{version:$v, previous_version:$prev, milestone:($v|split(".")[0]|tonumber), hashes:{chromium:$h}, time:1764547200000}]' > "$WORK/releases.json"
}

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
echo "$v $*" >> "$CTL/update-calls"
if [[ -f "$CTL/conflict-until-fixed" && ! -f "$CTL/fixed" ]]; then
  echo "patch 0001 does not apply to $v" >&2
  exit 3
fi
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
mkdir -p "$root/out/update"
printf 'target=%s\nsteps=sync env patches build_official package_official check_official\ncomplete=now\n' "$v" > "$root/out/update/state"
SH
chmod +x "$engine_seed/scripts/update_chromium.sh"
git -C "$engine_seed" init -q -b "$ENGINE_BRANCH"
git -C "$engine_seed" add -A
git -C "$engine_seed" commit -qm "Seed engine"
git -C "$engine_seed" remote add origin "$WORK/engine-remote.git"
git -C "$engine_seed" push -q origin "$ENGINE_BRANCH"
mkdir -p "$ARC_CHROMIUM_SRC" "$ARC_OWNER_ENGINE_REPO" "$ARC_OWNER_CHROMIUM_SRC"
git clone -q -b "$ENGINE_BRANCH" "$WORK/engine-remote.git" "$ARC_ENGINE_REPO"
printf 'CHROMIUM_SRC=%s\n' "$ARC_CHROMIUM_SRC" > "$ARC_ENGINE_REPO/scripts/env.local.sh"

real_xcode=""
for candidate in /Volumes/T9/Xcode-26.3.app/Contents/Developer /Applications/Xcode*.app/Contents/Developer; do
  if [[ -f "$candidate/../Info.plist" ]]; then real_xcode="$candidate"; break; fi
done
[[ -n "$real_xcode" ]] || real_xcode="$(xcode-select -p)"
export ARC_DEVELOPER_DIR="$real_xcode"

echo "preparing the gates: the real release-scope gate and stubbed VM gates"
find "$P/gates" -name '[0-9]*.sh' ! -name '10-release-scope.sh' -delete
for gate in 20-post-one 21-post-two; do
  cat > "$P/gates/$gate.sh" <<'SH'
#!/bin/bash
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"
main() {
  echo "$GATE_NAME" >> "$CTL/gate-order"
  if [[ "$(cat "$CTL/fail-gate" 2>/dev/null || true)" == "$GATE_NAME" ]]; then
    die "stubbed launch smoke crashed"
  fi
}
gate_finish main build
SH
done
printf '10-release-scope\n20-post-one\n21-post-two\n' > "$P/gates/REQUIRED"
chmod +x "$P"/gates/*.sh

run_state() { sed -n "s/^$1=//p" "$RUN/state" 2>/dev/null | tail -1; }
wait_run_end() {
  local previous_start="$1" _
  for _ in $(seq 1 1200); do
    if [[ "$(run_state started_at)" != "$previous_start" && ! -d "$STATE/run.lock" ]] &&
      [[ "$(run_state status)" =~ ^(done|failed|superseded)$ ]]; then
      return 0
    fi
    sleep 0.5
  done
  echo "run did not finish" >&2
  cat "$RUN/state" >&2 2>/dev/null || true
  return 1
}
poll() { "$P/poll.sh" > "$WORK/poll.out" 2> "$WORK/poll.err"; }
ntfy_count() { awk -F'\t' -v p="$1" -v t="$2" '$1 == "arc-e2e-topic" && $2 == p && index($3, t) { n++ } END { print n + 0 }' "$CTL/ntfy.log"; }
origin_main() { git -C "$WORK/origin.git" rev-parse main; }
origin_engine() { git -C "$WORK/origin.git" show "main:docs/update/v1/$1.payload.json" | jq -r '.release.engine'; }
github_releases() { jq -r '.releases | length' "$FAKE_GITHUB_STATE" 2>/dev/null || echo 0; }
pending_field() { jq -r ".$1 // empty" "$STATE/pending-target.json" 2>/dev/null || true; }
backdate_pending() {
  jq --arg t "$(date -u -v-2H '+%Y-%m-%dT%H:%M:%SZ')" '.detected_at = $t' "$STATE/pending-target.json" > "$WORK/pending.tmp"
  mv "$WORK/pending.tmp" "$STATE/pending-target.json"
}
ORIGIN_BEFORE="$(origin_main)"

echo "== milestone bump"
write_releases "$NEXT_MILESTONE_VERSION" "$((vmaj + 1)).0.$((vpatch + 100)).9"
poll
check "poll reports a manual milestone update" grep -q "manual update required: Chrome Stable $NEXT_MILESTONE_VERSION is milestone $((vmaj + 1))" "$WORK/poll.out"
check "milestone target is recorded as manual" test "$(pending_field version)/$(pending_field status)" = "$NEXT_MILESTONE_VERSION/manual-milestone"
check "milestone bump sends a high alert" test "$(ntfy_count 4 "Arc Alive milestone $((vmaj + 1)) needs a manual update")" = 1
poll
check "milestone alert is throttled on the next poll" test "$(ntfy_count 4 "Arc Alive milestone $((vmaj + 1)) needs a manual update")" = 1
check "milestone bump starts no run" test ! -e "$STATE/runs/$NEXT_MILESTONE_VERSION"
check "milestone bump builds nothing" test ! -e "$CTL/update-calls"
check "milestone bump publishes nothing" test "$(origin_main)/$(github_releases)" = "$ORIGIN_BEFORE/0"

echo "== T9 not mounted"
write_releases "$VERSION" "$LIVE"
mv "$WORK/T9" "$WORK/T9-unplugged"
poll
check "poll leaves the target pending without T9" grep -q "pending: Chromium $VERSION is newer than $LIVE" "$WORK/poll.out"
check "pending target is recorded" test "$(pending_field version)/$(pending_field status)" = "$VERSION/pending"
check "no T9 alert before the threshold" test "$(ntfy_count 4 "is waiting for the T9 SSD")" = 0
backdate_pending
backdated="$(pending_field detected_at)"
poll
check "T9 alert after the target waited past the threshold" test "$(ntfy_count 4 "Arc Alive $VERSION is waiting for the T9 SSD")" = 1
check "pending detection time survives polls" test "$(pending_field detected_at)" = "$backdated"
poll
check "T9 alert is throttled on the next poll" test "$(ntfy_count 4 "is waiting for the T9 SSD")" = 1
check "no run starts without T9" test ! -e "$RUN/state"
check "nothing is published without T9" test "$(origin_main)/$(github_releases)" = "$ORIGIN_BEFORE/0"
mv "$WORK/T9-unplugged" "$WORK/T9"

echo "== failed gate"
echo 20-post-one > "$CTL/fail-gate"
touch "$CTL/conflict-until-fixed"
poll
check "poll launches the run once T9 is back" grep -q "launched run for Chromium $VERSION" "$WORK/poll.out"
wait_run_end "" || true
check "run stops at the post-build gates" test "$(run_state status)/$(run_state failed_step)" = "failed/postbuild_gates"
check "the patch conflict started the fixer in a T3 thread" bash -c 'grep -q "|thread start --provider claudeAgent --model claude-opus-5-5 --option effort=medium " "$1" && grep -q "Target Chromium version: $2" "$3" && grep -q "T3 thread thr-e2e-1 ended with exit 0" "$4"/logs/fixer-1.log' _ "$CTL/t3-calls" "$VERSION" "$CTL/t3-brief" "$RUN"
check "the T3 fixer did not also run claude -p" bash -c '! grep -q -- "--effort high\|--output-format text" "$1" 2>/dev/null' _ "$CTL/claude-calls"
check "the build reran after the fixer" test "$(grep -c "^$VERSION " "$CTL/update-calls")" = 2
check "the real release-scope gate passed" bash -c 'test "$(cat "$1/gates/10-release-scope.pass")" = pre' _ "$RUN"
check "failed gate sends a high alert" test "$(ntfy_count 4 "Arc Alive autorelease failed at postbuild_gates")" = 1
check "failed gate alert names the gate" bash -c 'grep -q "stubbed launch smoke crashed" "$1"' _ "$CTL/ntfy.log"
check "failed gate blocks publish" bash -c 'test ! -e "$1/logs/publish.log" && test ! -e "$1/publish-state"' _ "$RUN"
check "failed gate leaves origin and GitHub untouched" test "$(origin_main)/$(github_releases)" = "$ORIGIN_BEFORE/0"
check "failed gate leaves the engine branch unpushed" bash -c '! git --git-dir="$1" log --format=%s "$2" | grep -q "^Target Chromium"' _ "$WORK/engine-remote.git" "$ENGINE_BRANCH"
poll
check "poll waits for the retry delay" grep -q "failed run for $VERSION waits" "$WORK/poll.out"

echo "== happy path"
rm -f "$CTL/fail-gate"
sed -i '' 's/^retry_after=.*/retry_after=0/' "$RUN/state"
first_start="$(run_state started_at)"
poll
check "poll relaunches the failed run after the retry delay" grep -q "launched run for Chromium $VERSION" "$WORK/poll.out"
wait_run_end "$first_start" || true
check "run finishes done" test "$(run_state status)" = "done"
check "every step completed in pipeline order" test "$(run_state completed_steps)" = "target ublock_update build engine_commit prebuild_gates package postbuild_gates publish engine_push"
check "the retry did not rebuild" test "$(grep -c "^$VERSION " "$CTL/update-calls")" = 2
check "both post-build gates ran on the retry" test "$(grep -c '^21-post-two$' "$CTL/gate-order")" = 1
check "stable targets the new engine" test "$(origin_engine stable)" = "$(jq -r .engine_serial "$RUN/release.json")"
check "beta targets the new engine" test "$(origin_engine beta)" = "$(jq -r .engine_serial "$RUN/release.json")"
check "stable carries the target Chromium" bash -c 'git -C "$1" show main:docs/update/v1/stable.payload.json | jq -e --arg v "$2" ".release.engine as \$e | .engines[] | select(.serial == \$e) | .chromium == \$v" >/dev/null' _ "$WORK/origin.git" "$VERSION"
check "GitHub release is immutable and carries one asset" bash -c 'tag="engine-$(jq -r .engine_serial "$1/release.json")"; test "$(jq -r --arg tag "$tag" ".releases[] | select(.tag_name == \$tag) | \"\(.draft) \(.immutable) \(.assets | length)\"" "$2")" = "false true 1"' _ "$RUN" "$FAKE_GITHUB_STATE"
check "publish result is recorded" test "$(jq -r .status "$RUN/publish-result.json")" = ok
check "engine branch was pushed" bash -c 'git --git-dir="$1" log -1 --format=%s "$3" | grep -qx "Target Chromium $2"' _ "$WORK/engine-remote.git" "$VERSION" "$ENGINE_BRANCH"
check "publication sends a default notification" test "$(ntfy_count 3 "published")" = 1
check "no urgent alert was sent" test "$(awk -F'\t' '$2 == 5' "$CTL/ntfy.log" | wc -l | tr -d ' ')" = 0
check "pending target is cleared after publishing" test ! -e "$STATE/pending-target.json"
check "the daily Claude check used the stub" grep -q -- "--output-format json" "$CTL/claude-calls"

git -C "$WORK/origin.git" show main:docs/update/v1/stable.json > "$WORK/live.json"
poll
check "poll sees the published engine as current" grep -q "no action: Chrome Stable $VERSION is not newer" "$WORK/poll.out"

echo
echo "$passes passed, $failures failed"
[[ "$failures" == 0 ]]
