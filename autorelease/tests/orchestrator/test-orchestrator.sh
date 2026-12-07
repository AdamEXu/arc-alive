#!/usr/bin/env bash
# shellcheck disable=SC2016
set -euo pipefail

SRC="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/arc-orchestrator-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
VERSION=159.0.8154.35
LIVE=159.0.8154.34
HASH=0123456789abcdef0123456789abcdef01234567

cleanup() {
  local pids
  pids="$(ps -ax -o pid=,args= | awk -v w="$WORK" 'index($0, w) { print $1 }')"
  if [[ -n "$pids" ]]; then
    # shellcheck disable=SC2086
    kill -KILL $pids 2>/dev/null || true
  fi
  if [[ "${KEEP_WORK:-0}" != 1 ]]; then
    rm -rf "$WORK"
  else
    echo "kept $WORK"
  fi
}
trap cleanup EXIT

failures=0
passes=0
pass() { passes=$((passes + 1)); printf 'ok    %s\n' "$1"; }
fail() { failures=$((failures + 1)); printf 'FAIL  %s\n' "$1"; [[ -z "${2:-}" ]] || printf '      %s\n' "$2"; }
check() {
  local name="$1"
  shift
  if "$@"; then pass "$name"; else fail "$name"; fi
}

P="$WORK/pipeline/autorelease"
CTL="$WORK/ctl"
STATE="$WORK/state"
RUN="$STATE/runs/$VERSION"
mkdir -p "$WORK/pipeline" "$CTL" "$WORK/home/.local/bin" "$WORK/tmp" "$WORK/bin"
cp -R "$SRC" "$P"
rm -rf "$P/tests"

if [[ "${ARC_TEST_BASH32:-0}" == 1 ]]; then
  ln -s /bin/bash "$WORK/bin/bash"
fi

export HOME="$WORK/home"
export PATH="$WORK/bin:$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export ARC_CONFIG="$WORK/no-config.env"
export ARC_T9="$WORK/T9"
export ARC_ENGINE_REPO="$WORK/T9/projects/arc-alive-release"
export ARC_CHROMIUM_SRC="$WORK/T9/chromium-release/src"
export ARC_DIST_REPO="$WORK/dist"
export ARC_DEVELOPER_DIR="$WORK/T9/Xcode-26.3.app/Contents/Developer"
export ARC_STATE_DIR="$STATE"
export ARC_NOTIFY_DRY_RUN=1
export ARC_NOTIFY_LOG="$WORK/notify.log"
export ARC_LIVE_MANIFEST_URL="file://$WORK/live.json"
export ARC_CHROME_RELEASES_URL="file://$WORK/releases.json"
export ARC_ENGINE_ORIGIN_OVERRIDE="$WORK/engine-remote.git"
export ARC_MIN_T9_FREE_GB=1
export ARC_MIN_ROOT_FREE_GB=1
export TMPDIR="$WORK/tmp"
export CTL
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
unset CLAUDE_CODE_OAUTH_TOKEN ARC_RELEASES_JSON_FILE ARC_LIVE_JSON_FILE ARC_SKIP_HEARTBEAT ARC_SKIP_TOKEN_CHECK ARC_SKIP_WATCHDOG_CHECK ARC_SKIP_UBLOCK_CHECK ARC_UBO_RELEASES_JSON_FILE 2>/dev/null || true

write_releases() {
  jq -n --arg v "$1" --arg prev "$LIVE" --arg h "$HASH" \
    '[{version:$v, previous_version:$prev, milestone:($v|split(".")[0]|tonumber), hashes:{chromium:$h}, time:1764547200000}]' > "$WORK/releases.json"
}

write_live() {
  local v="$1" body
  body="$(jq -nc --arg v "$v" '{serial:5, release:{id:"2026.48.7", engine:7}, engines:[{serial:7, name:($v + "-r13"), chromium:$v}]}')"
  if [[ "${2:-plain}" == envelope ]]; then
    jq -n --arg p "$(printf '%s' "$body" | base64)" '{payload:$p, signatures:[]}' > "$WORK/live.json"
  else
    printf '%s\n' "$body" > "$WORK/live.json"
  fi
}


write_ubo_feed() {
  local stable="$1" pre="$2" digest="${3-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef}"
  jq -n --arg stable "$stable" --arg pre "$pre" --arg digest "$digest" '[
    {tag_name:$pre, prerelease:true, draft:false, html_url:"https://example.invalid/pre", published_at:"2026-01-02T00:00:00Z", assets:[{name:("uBlock0_" + $pre + ".chromium.zip"), browser_download_url:"https://example.invalid/pre.zip", digest:"sha256:0"}]},
    {tag_name:$stable, prerelease:false, draft:false, html_url:"https://example.invalid/stable", published_at:"2026-01-01T00:00:00Z", assets:[{name:("uBlock0_" + $stable + ".chromium.zip"), browser_download_url:"https://example.invalid/stable.zip", digest:("sha256:" + $digest)}]}
  ]' > "$WORK/ubo-releases.json"
}

fake_ubo_sha() {
  python3 -c '
import hashlib, io, json, sys, zipfile
buffer = io.BytesIO()
with zipfile.ZipFile(buffer, "w") as archive:
    archive.writestr(zipfile.ZipInfo("uBlock0.chromium/manifest.json", (2026, 1, 1, 0, 0, 0)),
                     json.dumps({"manifest_version": 3, "name": "uBlock Origin", "version": sys.argv[1]}))
print(hashlib.sha256(buffer.getvalue()).hexdigest())
' "$1"
}

write_pending_ubo() {
  local digest="${2:-$(fake_ubo_sha "$1")}"
  mkdir -p "$STATE"
  jq -n --arg v "$1" --arg d "$digest" '{version:$v,bundled_version:"1.77.4",digest:$d,detected_at:"2026-01-01T00:00:00Z"}' > "$STATE/pending-ublock.json"
}

cat > "$HOME/.local/bin/gh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$CTL/gh-calls"
case "$1 $2" in
  "variable set") exit "$(cat "$CTL/gh-variable-rc" 2>/dev/null || echo 0)" ;;
  "workflow enable") exit 0 ;;
  "auth status") exit 0 ;;
esac
if [[ "$1" == api ]]; then
  case "$2" in
    */runs\?*) cat "$CTL/gh-runs" 2>/dev/null; exit 0 ;;
    */workflows/*)
      if [[ -f "$CTL/gh-wf-missing" ]]; then echo 'gh: Not Found (HTTP 404)' >&2; exit 1; fi
      cat "$CTL/gh-wf-state" 2>/dev/null || echo active
      exit 0
      ;;
  esac
fi
exit 0
SH

cat > "$HOME/.local/bin/claude" <<'SH'
#!/bin/bash
printf '%s|%s\n' "$PWD" "$*" >> "$CTL/claude-calls"
if [[ -t 0 ]]; then echo tty >> "$CTL/claude-stdin"; fi
data="$(cat)"
[[ -z "$data" ]] || echo "stdin had data" >> "$CTL/claude-stdin"
case "$*" in
  *"Reply with the single word OK"*)
    printf '%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:-none}" >> "$CTL/claude-health-token-seen"
    if [[ -f "$CTL/claude-broken" ]]; then echo '{"is_error":true,"result":"Invalid API key"}'; exit 1; fi
    echo '{"type":"result","is_error":false,"result":"OK"}'
    exit 0
    ;;
esac
printf '%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:-none}" >> "$CTL/claude-token-seen"
if [[ -f "$CTL/fixer-noop" ]]; then
  echo "could not fix this one"
  exit 0
fi
echo "ported" >> chromium-patches/0001-test.patch
git add chromium-patches/0001-test.patch
git commit -qm "Port the test patch to the new point release"
touch "$CTL/fixed"
echo "fixed"
SH

cat > "$HOME/.local/bin/pmset" <<'SH'
#!/bin/bash
if [[ -f "$CTL/on-battery" ]]; then
  echo "Now drawing from 'Battery Power'"
else
  echo "Now drawing from 'AC Power'"
fi
SH
mkdir -p "$WORK/t3bin"
cat > "$WORK/t3bin/t3" <<'SH'
#!/bin/bash
printf '%s|%s\n' "$PWD" "$*" >> "$CTL/t3-calls"
mode="$(cat "$CTL/t3-mode" 2>/dev/null || echo ok)"
status="$(cat "$CTL/t3-thread-status" 2>/dev/null || echo completed)"
busy_polls="$(cat "$CTL/t3-busy-polls" 2>/dev/null || echo 0)"
(( busy_polls > 0 )) && status=running
case "$1 $2" in
  "thread list")
    if [[ "$mode" == down ]]; then echo "error: could not reach the T3 server" >&2; exit 1; fi
    if [[ -f "$CTL/t3-thread-title" ]]; then
      jq -n --arg t "$(cat "$CTL/t3-thread-title")" --arg s "$status" '[{threadId:"thr-test-1", title:$t, status:$s, link:"https://app.t3.codes/threads/env/thr-test-1"}]'
    else
      echo '[]'
    fi
    exit 0
    ;;
  "thread show")
    if [[ "$mode" == down ]]; then echo "error: could not reach the T3 server" >&2; exit 1; fi
    (( busy_polls > 0 )) && echo $((busy_polls - 1)) > "$CTL/t3-busy-polls"
    jq -n --arg s "$status" --arg m "$(cat "$CTL/t3-runtime-mode" 2>/dev/null || echo full-access)" \
      '{thread:{threadId:"thr-test-1", status:$s, activeRunId:(if $s == "running" then "run-1" else null end), pendingRequestCount:0, pendingBackgroundTasks:[], runtimeMode:$m}, error:null}'
    exit 0
    ;;
  "thread start") ;;
  *) exit 0 ;;
esac
args=("$@")
project="${args[$((${#args[@]} - 2))]}"
title=""
for ((i = 0; i < ${#args[@]}; i++)); do [[ "${args[$i]}" == --title ]] && title="${args[$((i + 1))]}"; done
cat > "$CTL/t3-brief"
if [[ "$mode" == early-fail ]]; then echo "error: provider instance claudeAgent is not configured" >&2; exit 1; fi
printf '%s\n' "$title" > "$CTL/t3-thread-title"
case "$mode" in
  ask) echo '{"threadId":"thr-test-1","runId":"run-1","status":"waiting","reply":"Should I drop patch 0001?","error":null}'; exit 2 ;;
  fail) echo '{"threadId":"thr-test-1","runId":"run-1","status":"failed","reply":null,"error":"provider crashed"}'; exit 1 ;;
  hang) sleep 300 & echo $! > "$CTL/t3-hang-pid"; wait; exit 1 ;;
esac
cd "$project"
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
echo "ported" >> chromium-patches/0001-test.patch
git add chromium-patches/0001-test.patch
git -c commit.gpgsign=false commit -qm "Port the test patch in a T3 thread"
touch "$CTL/fixed"
echo '{"threadId":"thr-test-1","runId":"run-1","status":"completed","reply":"fixed in T3","error":null}'
SH
chmod +x "$HOME/.local/bin/gh" "$HOME/.local/bin/claude" "$HOME/.local/bin/pmset" "$WORK/t3bin/t3"

rm -rf "$P/gates"
mkdir -p "$P/gates"
cat > "$P/gates/10-scope.sh" <<'SH'
#!/bin/bash
set -eu
echo x >> "$CTL/gate-10"
echo pre > "$1/gates/10-scope.pass"
SH
cat > "$P/gates/12-hygiene.sh" <<'SH'
#!/bin/bash
set -eu
echo x >> "$CTL/gate-12"
dirty="$(git -C "$ARC_ENGINE_REPO" status --porcelain --untracked-files=all)"
if [[ -n "$dirty" ]]; then echo "FAIL 12-hygiene: release engine worktree is not clean: $dirty" >&2; exit 1; fi
echo pre > "$1/gates/12-hygiene.pass"
SH
cat > "$P/gates/20-post.sh" <<'SH'
#!/bin/bash
set -eu
echo x >> "$CTL/gate-20"
[[ "$(shasum -a 256 "$1/engine-asset.zip" | awk '{print $1}')" == "$(cat "$1/build-id")" ]]
cp "$1/build-id" "$1/gates/20-post.pass"
SH
printf '10-scope\n12-hygiene\n20-post\n' > "$P/gates/REQUIRED"
cat > "$P/package-engine.sh" <<'SH'
#!/bin/bash
set -eu
echo x >> "$CTL/package-calls"
printf 'engine for %s %s\n' "$(jq -r .version "$1/target.json")" "$$" > "$1/engine-asset.zip"
shasum -a 256 "$1/engine-asset.zip" | awk '{print $1}' > "$1/build-id"
if [[ -f "$CTL/supersede-after-package" ]]; then
  jq -nc --arg v "$(jq -r .version "$1/target.json")" '{release:{id:"owner", engine:9}, engines:[{serial:9, name:($v + "-r20"), chromium:$v}]}' > "$CTL/../live.json"
fi
SH
cat > "$P/publish.sh" <<'SH'
#!/bin/bash
set -eu
echo x >> "$CTL/publish-calls"
build_id="$(tr -d '[:space:]' < "$1/build-id")"
while IFS= read -r gate; do
  [[ -n "$gate" ]] || continue
  case "$gate" in 1[0-9]-*) expected=pre ;; *) expected="$build_id" ;; esac
  [[ -f "$1/gates/$gate.pass" && "$(tr -d '[:space:]' < "$1/gates/$gate.pass")" == "$expected" ]] || { echo "refuse: $gate" >&2; exit 2; }
done < "$(dirname "$0")/gates/REQUIRED"
case "$(cat "$CTL/publish-mode" 2>/dev/null || echo ok)" in
  fail) exit 1 ;;
  refuse) exit 2 ;;
  burn) exit 5 ;;
  burn-once)
    if [[ ! -f "$CTL/publish-burned" ]]; then
      touch "$CTL/publish-burned"
      exit 5
    fi
    ;;
  stable-only)
    echo "Beta stays on release 2026.48.95 because its runtime 6 differs from the stable runtime 5." > "$1/publish-skipped"
    ;;
  rollback)
    echo "error: beta carries a rollback directive from engine 7; autonomous publishing stays paused until the owner clears it" >&2
    exit 6
    ;;
esac
echo "2026.49.0" > "$1/publish-release-id"
SH
chmod +x "$P"/gates/*.sh "$P/package-engine.sh" "$P/publish.sh"

git init -q --bare -b main "$WORK/engine-remote.git"
seed="$WORK/engine-seed"
mkdir -p "$seed/scripts" "$seed/chromium-patches"
printf '%s\n' "$LIVE" > "$seed/CHROMIUM_TAG"
printf 'diff --git a/x b/x\n' > "$seed/chromium-patches/0001-test.patch"
printf 'out/\nscripts/env.local.sh\n' > "$seed/.gitignore"
cat > "$seed/scripts/update_chromium.sh" <<'SH'
#!/bin/bash
set -u
root="$(cd "$(dirname "$0")/.." && pwd)"
v="$1"
mode="$(cat "$CTL/update-mode" 2>/dev/null || echo ok)"
printf '%s|%s|%s|%s\n' "$*" "$mode" "$(git -C "$root" log -1 --format=%s)" "${DEVELOPER_DIR:-}" >> "$CTL/update-calls"
printf '%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:-none}" >> "$CTL/update-token-seen"
mkdir -p "$root/out/update"
echo "$v" > "$root/CHROMIUM_TAG"
unfinished() { printf 'target=%s\nsteps=sync env\ncomplete=\n' "$v" > "$root/out/update/state"; }
case "$mode" in
  fail1-once)
    if [[ ! -f "$CTL/failed-once" ]]; then touch "$CTL/failed-once"; unfinished; echo "error: transient fetch failure"; exit 1; fi ;;
  fail3-until-fixed)
    if [[ ! -f "$CTL/fixed" ]]; then unfinished; echo "CONFLICT in 0001-test.patch"; exit 3; fi ;;
  fail4-until-fixed)
    if [[ ! -f "$CTL/fixed" ]]; then unfinished; echo "FAIL check_framework"; exit 4; fi ;;
  block)
    unfinished
    sleep 300 &
    echo $! > "$CTL/orphan-pid"
    touch "$CTL/blocking"
    wait
    exit 1 ;;
  hang)
    unfinished
    sleep 300 &
    echo $! > "$CTL/hang-pid"
    wait
    exit 1 ;;
  vanish)
    unfinished
    mv "$ARC_T9" "$ARC_T9.gone"
    exit 1 ;;
  owner-push)
    rm -rf "$CTL/owner-clone"
    git clone -q -b chromium-159-stable "$ARC_ENGINE_ORIGIN_OVERRIDE" "$CTL/owner-clone"
    echo owner >> "$CTL/owner-clone/OWNER-NOTES"
    git -C "$CTL/owner-clone" add OWNER-NOTES
    git -C "$CTL/owner-clone" commit -qm "Owner change pushed during the build"
    git -C "$CTL/owner-clone" push -q origin HEAD:chromium-159-stable ;;
esac
printf 'target=%s\nsteps=sync env patches build_official package_official check_official\ncomplete=now\n' "$v" > "$root/out/update/state"
exit 0
SH
cat > "$seed/scripts/fetch_bundled_extensions.py" <<'PY'
#!/usr/bin/env python3
import hashlib, json, os, pathlib, sys, zipfile

if os.path.exists(os.path.join(os.environ.get('CTL', ''), 'ubo-fetch-fail')):
    raise SystemExit('error: simulated uBlock Origin download failure')
version = sys.argv[sys.argv.index('--pin') + 1] if '--pin' in sys.argv else '1.77.4'
root = pathlib.Path(__file__).resolve().parent.parent
out = root / 'out' / 'bundled-extensions'
out.mkdir(parents=True, exist_ok=True)
name = f'uBlock0_{version}.chromium.zip'
path = out / name
manifest = json.dumps({'manifest_version': 3, 'name': 'uBlock Origin', 'version': version})
with zipfile.ZipFile(path, 'w') as archive:
    archive.writestr(zipfile.ZipInfo('uBlock0.chromium/manifest.json', (2026, 1, 1, 0, 0, 0)), manifest)
sha = hashlib.sha256(path.read_bytes()).hexdigest()
pin = {
    'version': version,
    'file': name,
    'url': f'https://github.com/gorhill/uBlock/releases/download/{version}/{name}',
    'sha256': sha,
    'root': 'uBlock0.chromium',
    'id': 'lgcmfmbjfpdmlpamhngpdpbdakjgmibd',
}
(root / 'bundled-extensions' / 'ublock-origin.json').write_text(json.dumps(pin, indent=2) + '\n')
PY
mkdir -p "$seed/bundled-extensions"
cat > "$seed/bundled-extensions/ublock-origin.json" <<'JSON'
{
  "version": "1.77.4",
  "file": "uBlock0_1.77.4.chromium.zip",
  "url": "https://github.com/gorhill/uBlock/releases/download/1.77.4/uBlock0_1.77.4.chromium.zip",
  "sha256": "0000000000000000000000000000000000000000000000000000000000000000",
  "root": "uBlock0.chromium",
  "id": "lgcmfmbjfpdmlpamhngpdpbdakjgmibd"
}
JSON
chmod +x "$seed/scripts/update_chromium.sh" "$seed/scripts/fetch_bundled_extensions.py"
git -C "$seed" init -q -b chromium-159-stable
git -C "$seed" add -A
git -C "$seed" commit -qm "Seed engine"
git -C "$seed" remote add origin "$WORK/engine-remote.git"
git -C "$seed" push -q origin chromium-159-stable
SEED_SHA="$(git -C "$seed" rev-parse HEAD)"
mkdir -p "$WORK/T9/projects" "$ARC_CHROMIUM_SRC" "$(dirname "$ARC_DEVELOPER_DIR")"
real_xcode=""
for candidate in /Volumes/T9/Xcode-26.3.app/Contents/Developer /Applications/Xcode*.app/Contents/Developer "$(xcode-select -p)"; do
  if [[ -f "$candidate/../Info.plist" ]]; then real_xcode="$candidate"; break; fi
done
[[ -n "$real_xcode" ]] || real_xcode="$(xcode-select -p)"
ln -s "$real_xcode" "$ARC_DEVELOPER_DIR"
git clone -q -b chromium-159-stable "$WORK/engine-remote.git" "$ARC_ENGINE_REPO"
git -C "$ARC_ENGINE_REPO" checkout -q -b release-159 --track origin/chromium-159-stable
git -C "$ARC_ENGINE_REPO" config commit.gpgsign true
git -C "$ARC_ENGINE_REPO" config gpg.format ssh
git -C "$ARC_ENGINE_REPO" config user.signingkey "$WORK/no-such-signing-key.pub"
cat > "$WORK/engine-remote.git/hooks/pre-receive" <<SH
#!/bin/bash
if [[ -f "$CTL/reject-engine-push" ]]; then echo "rejected for test" >&2; exit 1; fi
SH
chmod +x "$WORK/engine-remote.git/hooks/pre-receive"
printf 'CHROMIUM_SRC=%s\n' "$ARC_CHROMIUM_SRC" > "$ARC_ENGINE_REPO/scripts/env.local.sh"

git init -q --bare -b main "$WORK/dist-remote.git"
git clone -q "$WORK/dist-remote.git" "$ARC_DIST_REPO" 2>/dev/null
git -C "$ARC_DIST_REPO" commit -q --allow-empty -m "Seed dist"
git -C "$ARC_DIST_REPO" push -q origin HEAD:main

recent_iso() { date -u -v-1H '+%Y-%m-%dT%H:%M:%SZ'; }
reset_ctl() {
  rm -rf "$CTL"
  mkdir -p "$CTL"
  printf 'completed\tsuccess\t%s\n' "$(recent_iso)" > "$CTL/gh-runs"
}
reset_state() {
  rm -rf "$STATE"
  : > "$WORK/notify.log"
}
mark_daily_checks_done() {
  mkdir -p "$STATE"
  date +%s > "$STATE/token-check-at"
  date +%s > "$STATE/watchdog-check-at"
  date +%s > "$STATE/ublock-check-at"
}
count() { [[ -f "$1" ]] && wc -l < "$1" | tr -d ' ' || echo 0; }
notified() { grep -q -- "$1" "$WORK/notify.log" 2>/dev/null; }
notify_count() { grep -c -- "$1" "$WORK/notify.log" 2>/dev/null || true; }
run_state() { sed -n "s/^$1=//p" "$RUN/state" 2>/dev/null | tail -1; }
poll() { "$P/poll.sh" "$@" > "$WORK/poll.out" 2> "$WORK/poll.err"; }
heartbeat_sent() { grep -q '^variable set AUTORELEASE_HEARTBEAT' "$CTL/gh-calls" 2>/dev/null; }
wait_run_end() {
  local _
  local launched started
  for _ in $(seq 1 240); do
    launched="$(cat "$RUN/launched-at" 2>/dev/null || echo 0)"
    started="$(run_state started_at)"
    if (( ${started:-0} >= launched )) && [[ ! -d "$STATE/run.lock" ]] && [[ "$(run_state status)" =~ ^(done|failed|superseded)$ ]]; then
      return 0
    fi
    sleep 0.25
  done
  echo "run did not finish; state:" >&2
  cat "$RUN/state" >&2 2>/dev/null || true
  tail -20 "$RUN/logs/launch.log" >&2 2>/dev/null || true
  return 1
}
reset_engine() {
  git --git-dir="$WORK/engine-remote.git" update-ref refs/heads/chromium-159-stable "$SEED_SHA"
  git -C "$ARC_ENGINE_REPO" rebase --abort >/dev/null 2>&1 || true
  rm -rf "$ARC_ENGINE_REPO/out"
  git -C "$ARC_ENGINE_REPO" fetch -q origin
  git -C "$ARC_ENGINE_REPO" reset -q --hard origin/chromium-159-stable
  git -C "$ARC_ENGINE_REPO" clean -qfd
}
remote_log() { git --git-dir="$WORK/engine-remote.git" log --format=%s chromium-159-stable; }
fresh() {
  reset_ctl
  reset_state
  reset_engine
  mark_daily_checks_done
  write_releases "$VERSION"
  write_live "$LIVE"
}

echo "== poll decisions"
fresh
write_live "$VERSION" envelope
poll
check "live manifest current (signed envelope) means no action" grep -q 'no action: Chrome Stable 159.0.8154.35 is not newer' "$WORK/poll.out"
check "heartbeat sent on a no-action poll" heartbeat_sent

fresh
poll --dry-run
check "dry run decides to launch" grep -q 'would launch' "$WORK/poll.out"
check "dry run writes no state" test ! -e "$STATE/pending-target.json"
check "dry run sends no heartbeat" test ! -e "$CTL/gh-calls"

fresh
mv "$WORK/T9" "$WORK/T9.away"
poll
check "T9 absent keeps the target pending" grep -q 'is absent' "$WORK/poll.out"
check "heartbeat sent while T9 is absent" heartbeat_sent
check "no T9 notification in the first 30 minutes" test "$(notify_count 'waiting for the T9 SSD')" = 0
jq '.detected_at = "2020-01-01T00:00:00Z"' "$STATE/pending-target.json" > "$WORK/p.json" && mv "$WORK/p.json" "$STATE/pending-target.json"
poll
check "pending target notifies when T9 stays absent" test "$(notify_count 'waiting for the T9 SSD')" = 1
poll
check "T9 absence notification is throttled" test "$(notify_count 'waiting for the T9 SSD')" = 1
check "detected_at survives later polls" grep -q '2020-01-01' "$STATE/pending-target.json"
mv "$WORK/T9.away" "$WORK/T9"

fresh
mkdir -p "$WORK/fakerun"
printf '#!/bin/bash\nsleep 60\n' > "$WORK/fakerun/run.sh"
chmod +x "$WORK/fakerun/run.sh"
"$WORK/fakerun/run.sh" &
fake_pid=$!
mkdir -p "$STATE/run.lock"
echo "$fake_pid" > "$STATE/run.lock/pid"
poll
check "active run lock means no second launch" grep -q 'run already active' "$WORK/poll.out"
check "heartbeat sent while a run is in progress" heartbeat_sent
kill "$fake_pid" 2>/dev/null || true
wait "$fake_pid" 2>/dev/null || true
rm -rf "$STATE/run.lock"

fresh
ARC_MIN_T9_FREE_GB=999999 poll
check "low disk space refuses to launch" grep -q 'not enough free disk space' "$WORK/poll.out"
check "low disk space notifies" notified 'low disk space'
check "low disk space launches nothing" test ! -e "$RUN/launched-at"

fresh
touch "$CTL/on-battery"
write_live "$VERSION"
poll
poll
check "battery power notifies once" test "$(notify_count 'running on battery')" = 1
rm -f "$CTL/on-battery"
poll
check "AC power clears the battery flag" test ! -e "$STATE/on-battery-notified"

echo "== daily checks"
fresh
write_live "$VERSION"
rm -f "$STATE/token-check-at" "$STATE/watchdog-check-at"
echo disabled_inactivity > "$CTL/gh-wf-state"
printf 'completed\tsuccess\t2020-01-01T00:00:00Z\n' > "$CTL/gh-runs"
poll
check "disabled watchdog workflow is re-enabled" grep -q '^workflow enable autorelease-watchdog.yml' "$CTL/gh-calls"
check "stale watchdog run notifies high" grep -q $'^high\tArc Alive watchdog is not running' "$WORK/notify.log"
check "claude health check uses the fixer flags" grep -q -- '--model opus --effort medium --permission-mode bypassPermissions --permission-prompts none' "$CTL/claude-calls"
check "claude health check has stdin closed" test ! -e "$CTL/claude-stdin"
check "healthy claude does not notify" test "$(notify_count 'cannot run claude')" = 0
poll
check "watchdog check runs once per day" test "$(grep -c 'workflows/autorelease-watchdog' "$CTL/gh-calls")" = 2
fresh
write_live "$VERSION"
rm -f "$STATE/token-check-at" "$STATE/watchdog-check-at"
printf 'completed\tfailure\t%s\n' "$(recent_iso)" > "$CTL/gh-runs"
touch "$CTL/claude-broken"
poll
check "failed watchdog run notifies high" grep -q $'^high\tArc Alive watchdog run failed' "$WORK/notify.log"
check "broken claude notifies urgent" grep -q $'^urgent\tArc Alive autorelease cannot run claude' "$WORK/notify.log"
fresh
write_live "$VERSION"
rm -f "$STATE/watchdog-check-at"
touch "$CTL/gh-wf-missing"
poll
check "missing watchdog workflow notifies" notified 'watchdog workflow is missing'

echo "== poll crash"
fresh
rm -rf "$STATE"
printf 'not a directory\n' > "$STATE"
set +e
poll
crash_rc=$?
set -e
check "unwritable state makes poll fail" test "$crash_rc" != 0
check "crashing poll notifies" notified 'poll is crashing'
check "crashing poll withholds the heartbeat" bash -c '! grep -q "^variable set" "$1/gh-calls" 2>/dev/null' _ "$CTL"
rm -f "$STATE"

echo "== happy path"
fresh
mkdir -p "$TMPDIR/arc-alive-build.lock"
poll
check "poll launches the run" grep -q 'launched run for Chromium' "$WORK/poll.out"
wait_run_end || true
check "run finishes done" test "$(run_state status)" = "done"
check "steps ran in order" test "$(run_state completed_steps)" = "target ublock_update build engine_commit prebuild_gates package postbuild_gates publish engine_push"
check "pre-build gates ran before and after the build" test "$(count "$CTL/gate-12")" = 2
check "publish ran once" test "$(count "$CTL/publish-calls")" = 1
check "engine branch pushed with the target commit" test "$(remote_log | head -1)" = "Target Chromium $VERSION"
check "update ran with the T9 Xcode and --official" grep -q "^$VERSION --official|ok|Seed engine|$ARC_DEVELOPER_DIR\$" "$CTL/update-calls"
check "published notification sent" notified 'Arc Alive 2026.49.0 published'
check "pending target cleared after publish" test ! -e "$STATE/pending-target.json"
check "the release repo demands a signature this Mac cannot make" bash -c '! git -C "$1" commit -q --allow-empty -m probe 2>/dev/null' _ "$ARC_ENGINE_REPO"
check "pipeline engine commits are unsigned under that config" bash -c 'test "$(git -C "$1" log -1 --format=%s)" = "Target Chromium $2" && ! git -C "$1" cat-file commit HEAD | grep -q "^gpgsig"' _ "$ARC_ENGINE_REPO" "$VERSION"
if pgrep -f 'update_chromium\.sh|scripts/build\.sh|scripts/package\.sh|run_vm_tests|(^|/)(autoninja|ninja|siso)( |$)' >/dev/null 2>&1; then
  pass "stale build lock check skipped: a real build is running on this Mac"
else
  check "stale build lock from a killed build is removed" test ! -d "$TMPDIR/arc-alive-build.lock"
fi
poll
check "done run waits for the manifest without relaunching" grep -q 'is done; waiting' "$WORK/poll.out"


echo "== uBlock Origin"
fresh
write_releases "$LIVE"
write_live "$LIVE"
write_ubo_feed 1.77.5 1.77.6
rm -f "$STATE/ublock-check-at"
env ARC_UBO_RELEASES_JSON_FILE="$WORK/ubo-releases.json" "$P/poll.sh" > "$WORK/poll.out" 2> "$WORK/poll.err"
check "daily uBO check records the newer stable" bash -c 'test "$(jq -r .version "$1")" = 1.77.5' _ "$STATE/pending-ublock.json"
check "daily uBO check skips the newer prerelease" bash -c '! grep -q 1.77.6 "$1"' _ "$STATE/pending-ublock.json"

fresh
write_releases "$LIVE"
write_live "$LIVE"
write_ubo_feed 1.77.4 1.77.5
rm -f "$STATE/ublock-check-at"
env ARC_UBO_RELEASES_JSON_FILE="$WORK/ubo-releases.json" "$P/poll.sh" > "$WORK/poll.out" 2> "$WORK/poll.err"
check "current uBO with only a newer prerelease stays pending-free" test ! -e "$STATE/pending-ublock.json"

fresh
write_releases "$LIVE"
write_live "$LIVE"
write_pending_ubo 1.77.5
poll --dry-run
check "same-Chromium uBO run is launched with its content version" grep -q "run.sh $LIVE --ublock-version 1.77.5" "$WORK/poll.out"

fresh
write_releases "$LIVE"
write_live "$LIVE"
write_pending_ubo 1.77.5
"$P/run.sh" "$LIVE" --ublock-version 1.77.5 > "$WORK/run.out" 2>&1 || true
CRUN="$STATE/runs/$LIVE-ublock-1.77.5"
check "uBO content run finishes" bash -c 'test "$(sed -n "s/^status=//p" "$1/state" | tail -1)" = done' _ "$CRUN"
check "uBO content build is forced once" grep -q "^$LIVE --official --force|ok|" "$CTL/update-calls"
check "uBO commit is pushed" test "$(remote_log | head -1)" = "Update bundled uBlock Origin to 1.77.5"
check "uBO pin is pushed" bash -c 'test "$(git --git-dir="$1" show chromium-159-stable:bundled-extensions/ublock-origin.json | jq -r .version)" = 1.77.5' _ "$WORK/engine-remote.git"
check "uBO pending file is cleared after publish" test ! -e "$STATE/pending-ublock.json"

fresh
write_releases "$VERSION"
write_live "$LIVE"
write_pending_ubo 1.77.5
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "uBO rides along with a Chromium run" test "$(remote_log | head -1)" = "Target Chromium $VERSION; update bundled uBlock Origin to 1.77.5"
check "Chromium piggyback build is not forced" bash -c '! grep -q -- "--force" "$1"' _ "$CTL/update-calls"

fresh
write_releases "$LIVE"
write_live "$LIVE"
touch "$CTL/ubo-fetch-fail"
"$P/run.sh" "$LIVE" --ublock-version 1.77.5 > "$WORK/run.out" 2>&1 || true
CRUN="$STATE/runs/$LIVE-ublock-1.77.5"
check "uBO verification failure fails the content run" bash -c 'test "$(sed -n "s/^status=//p" "$1/state" | tail -1)/$(sed -n "s/^failed_step=//p" "$1/state" | tail -1)" = failed/ublock_update' _ "$CRUN"
check "failed uBO update restores the old pin" bash -c 'test "$(jq -r .version "$1/bundled-extensions/ublock-origin.json")" = 1.77.4' _ "$ARC_ENGINE_REPO"

fresh
write_releases "$LIVE"
write_live "$LIVE"
write_pending_ubo 1.77.5 1111111111111111111111111111111111111111111111111111111111111111
"$P/run.sh" "$LIVE" --ublock-version 1.77.5 > "$WORK/run.out" 2>&1 || true
CRUN="$STATE/runs/$LIVE-ublock-1.77.5"
check "uBO zip that differs from GitHub's digest fails the content run" bash -c 'test "$(sed -n "s/^failed_step=//p" "$1/state" | tail -1)" = ublock_update' _ "$CRUN"
check "uBO digest mismatch restores the old pin" bash -c 'test "$(jq -r .version "$1/bundled-extensions/ublock-origin.json")" = 1.77.4' _ "$ARC_ENGINE_REPO"
check "uBO digest mismatch never builds" test ! -e "$CTL/update-calls"

fresh
write_releases "$LIVE"
write_live "$LIVE"
write_pending_ubo 1.77.4
"$P/run.sh" "$LIVE" --ublock-version 1.77.4 > "$WORK/run.out" 2>&1 || true
CRUN="$STATE/runs/$LIVE-ublock-1.77.4"
check "uBO content run for an already bundled version stops as superseded" bash -c 'test "$(sed -n "s/^status=//p" "$1/state" | tail -1)" = superseded' _ "$CRUN"
check "already bundled uBO content run never builds or publishes" bash -c 'test ! -e "$1/update-calls" && test ! -e "$1/publish-calls"' _ "$CTL"
check "already bundled uBO clears the pending file" test ! -e "$STATE/pending-ublock.json"

fresh
write_releases "$LIVE"
write_live "$LIVE"
write_pending_ubo 1.77.5
mkdir -p "$STATE/runs/$LIVE/logs"
jq -n --arg v "$LIVE" '{version:$v,milestone:159,chromium_hash:"x",time:1}' > "$STATE/runs/$LIVE/target.json"
printf 'completed_steps=target build engine_commit prebuild_gates package postbuild_gates publish\nstatus=failed\nretry_after=%s\n' "$(( $(date +%s) + 3600 ))" > "$STATE/runs/$LIVE/state"
poll --dry-run
check "uBO content run waits while a published run still has to push its engine" grep -q 'waits until the published run pushes' "$WORK/poll.out"
check "no uBO content run launches before that engine push" bash -c '! grep -q -- "--ublock-version" "$1"' _ "$WORK/poll.out"

fresh
write_releases "$LIVE"
write_live "$LIVE"
write_ubo_feed 1.77.5 1.77.6 ""
rm -f "$STATE/ublock-check-at"
env ARC_UBO_RELEASES_JSON_FILE="$WORK/ubo-releases.json" "$P/poll.sh" > "$WORK/poll.out" 2> "$WORK/poll.err"
check "uBO release without a GitHub digest is not recorded" test ! -e "$STATE/pending-ublock.json"
check "failed uBO check retries within the hour" bash -c 'test $(( $(cat "$1/ublock-check-at") + 86400 - $(date +%s) )) -le 3600' _ "$STATE"
check "a single failed uBO check does not notify" bash -c '! grep -q "uBlock Origin check failed" "$1"' _ "$WORK/notify.log"

echo "== fixer"
fresh
echo fail4-until-fixed > "$CTL/update-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "exit 4 starts the fixer and the run completes" test "$(run_state status)" = "done"
check "fixer ran once at effort medium in the release worktree" bash -c 'test "$(grep -c -- "--effort" "$1")" = 1 && grep -q "^$2|-p --model opus --effort medium --permission-mode bypassPermissions --permission-prompts none" "$1"' _ "$CTL/claude-calls" "$ARC_ENGINE_REPO"
check "fixer had stdin closed" test ! -e "$CTL/claude-stdin"
check "without the T3 CLI the fixer log names the claude -p path" grep -q 'agent path: claude -p (opus, effort medium) because the T3 CLI is not executable' "$RUN/logs/fixer-1.log"
check "without the T3 CLI a low note is sent" grep -q $'^low\tArc Alive fixer ran without T3' "$WORK/notify.log"
check "fixer prompt forbids weakening checks" grep -q 'Never weaken a check' "$RUN/logs/fixer-1.prompt.md"
check "fixer prompt names exit 4" grep -q 'exit code: 4' "$RUN/logs/fixer-1.prompt.md"
check "fixer commit and target commit pushed" bash -c 'remote_log() { git --git-dir="$1" log --format=%s chromium-159-stable; }; remote_log "$1" | head -2 | tr "\n" "|" | grep -q "^Target Chromium $2|Port the test patch"' _ "$WORK/engine-remote.git" "$VERSION"

fresh
echo fail3-until-fixed > "$CTL/update-mode"
touch "$CTL/fixer-noop"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "two failed fixer attempts fail the build step" test "$(run_state status)/$(run_state failed_step)" = "failed/build"
check "fixer efforts were medium then high" bash -c 'grep -o -- "--effort [a-z]*" "$1" | tr "\n" " " | grep -qx -- "--effort medium --effort high "' _ "$CTL/claude-calls"
check "failure retries in two hours" test "$(( $(run_state retry_after) - $(run_state failed_at) ))" = 7200
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "a retried run gets a fresh fixer budget" test "$(grep -c -- '--effort' "$CTL/claude-calls")" = 4
ARC_FIXER_MAX_TOTAL=4 "$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "exhausted fixer budget does not call claude again" test "$(grep -c -- '--effort' "$CTL/claude-calls")" = 4
check "exhausted fixer budget notifies urgent" grep -q $'^urgent\tArc Alive autorelease failed at build' "$WORK/notify.log"
touch "$CTL/fixed"
ARC_FIXER_MAX_TOTAL=4 "$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "after the fixer budget a human-fixed tree still completes" test "$(run_state status)" = "done"

fresh
echo fail1-once > "$CTL/update-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "exit 1 is retried once without the fixer" test "$(run_state status)/$(count "$CTL/claude-calls")" = "done/0"

echo "== fixer through T3"
export ARC_T3_BIN="$WORK/t3bin/t3"
fresh
echo fail4-until-fixed > "$CTL/update-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "T3 fixer completes the run" test "$(run_state status)" = "done"
check "T3 preflight lists the release tree's threads" grep -q "|thread list --project $ARC_ENGINE_REPO --json\$" "$CTL/t3-calls"
check "T3 thread runs opus at medium effort in the release tree and waits" grep -qE "\|thread start --provider claudeAgent --model claude-opus-5-5 --option effort=medium --title Arc Alive fixer: Chromium $VERSION attempt 1 \(.*\) --wait --json $ARC_ENGINE_REPO -\$" "$CTL/t3-calls"
check "T3 brief opens with the unattended preamble" bash -c 'head -1 "$1" | grep -q "do not start subagents or workflows, do not delegate" && head -1 "$1" | grep -q "do not schedule tasks" && head -1 "$1" | grep -q "do not ask questions or wait for approval"' _ "$CTL/t3-brief"
check "T3 preamble overrides global delegation, approval and commit instructions" bash -c 'head -1 "$1" | grep -q "override every global, user or project instruction you have loaded (including any CLAUDE.md) about delegation, subagents, workflows, asking for approval or confirmation, and committing or pushing" && head -1 "$1" | grep -q "git -c commit.gpgsign=false commit, and never push"' _ "$CTL/t3-brief"
check "T3 brief carries the fixer prompt" grep -q "Target Chromium version: $VERSION" "$CTL/t3-brief"
check "T3 fixer does not run claude -p" test "$(count "$CTL/claude-calls")" = 0
check "T3 fixer log names the path and the thread" bash -c 'grep -q "agent path: T3 thread" "$1" && grep -q "T3 thread thr-test-1 ended with exit 0" "$1" && grep -q "fixed in T3" "$1"' _ "$RUN/logs/fixer-1.log"
check "T3 fixer commit is pushed" bash -c 'git --git-dir="$1" log --format=%s chromium-159-stable | grep -q "^Port the test patch in a T3 thread"' _ "$WORK/engine-remote.git"
check "T3 fixer sends no T3 alert" test "$(notify_count 'T3')" = 0

fresh
echo fail3-until-fixed > "$CTL/update-mode"
echo ask > "$CTL/t3-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "T3 question fails both fixer attempts and the build step" test "$(run_state status)/$(run_state failed_step)/$(grep -c '|thread start' "$CTL/t3-calls")" = "failed/build/2"
check "T3 question sends a high alert with the thread and question" grep -q $'^high\tArc Alive fixer agent asked a question\t.*thr-test-1.*Should I drop patch 0001' "$WORK/notify.log"
check "T3 question does not fall back to claude -p" test "$(count "$CTL/claude-calls")" = 0

fresh
echo fail3-until-fixed > "$CTL/update-mode"
echo fail > "$CTL/t3-mode"
echo approval-required > "$CTL/t3-runtime-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "failed T3 thread fails the attempt without claude -p" test "$(run_state status)/$(count "$CTL/claude-calls")" = "failed/0"
check "failed T3 thread logs its error" grep -q "T3 thread thr-test-1 ended with exit 1" "$RUN/logs/fixer-1.log"
check "a fixer thread outside full-access mode sends a high alert" grep -q $'^high\tArc Alive fixer thread was not full-access\t.*approval-required' "$WORK/notify.log"

fresh
echo fail3-until-fixed > "$CTL/update-mode"
echo down > "$CTL/t3-mode"
touch "$CTL/fixer-noop"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "T3 down falls back to claude -p for both attempts" test "$(grep -c -- '--effort' "$CTL/claude-calls")/$(grep -c '|thread start' "$CTL/t3-calls" || true)" = "2/0"
check "T3 down logs the fallback path" grep -q 'agent path: claude -p (opus, effort medium) because the T3 server did not list threads' "$RUN/logs/fixer-1.log"
check "T3 down sends one throttled low note" test "$(grep -c $'^low\tArc Alive fixer ran without T3' "$WORK/notify.log")" = 1

fresh
echo fail4-until-fixed > "$CTL/update-mode"
echo early-fail > "$CTL/t3-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "T3 CLI failing before a thread falls back to claude -p" test "$(run_state status)/$(grep -c -- '--effort' "$CTL/claude-calls")" = "done/1"
check "early T3 failure is logged as the fallback reason" grep -q 'because the T3 CLI exited 1 before starting a thread: error: provider instance claudeAgent is not configured' "$RUN/logs/fixer-1.log"

fresh
echo fail3-until-fixed > "$CTL/update-mode"
echo hang > "$CTL/t3-mode"
echo 2 > "$CTL/t3-busy-polls"
ARC_FIXER_TIMEOUT=3 ARC_T3_IDLE_GRACE=20 ARC_T3_IDLE_POLL=1 "$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
t3_hang_pid="$(cat "$CTL/t3-hang-pid" 2>/dev/null || echo 0)"
check "T3 timeout fails the build step" test "$(run_state status)/$(run_state failed_step)" = "failed/build"
check "T3 timeout kills the CLI" bash -c '! kill -0 "$1" 2>/dev/null' _ "$t3_hang_pid"
check "T3 timeout is logged" grep -q 'fixer agent timed out after 3 seconds' "$RUN/logs/fixer-1.log"
check "T3 timeout waits for the still-running thread to stop" bash -c 'grep -q "T3 thread thr-test-1 outlived the 3 second fixer timeout" "$1" && grep -q "T3 thread thr-test-1 stopped" "$1"' _ "$RUN/logs/fixer-1.log"
check "the update reruns only after the timed-out thread stopped" test "$(count "$CTL/update-calls")/$(cat "$CTL/t3-busy-polls")" = "3/0"
check "T3 timeout finds the thread and sends a high alert" grep -q $'^high\tArc Alive fixer agent timed out in T3\t.*thr-test-1.*waited until the thread stopped' "$WORK/notify.log"
check "T3 timeout does not fall back to claude -p" test "$(count "$CTL/claude-calls")" = 0

fresh
echo fail3-until-fixed > "$CTL/update-mode"
echo hang > "$CTL/t3-mode"
echo running > "$CTL/t3-thread-status"
ARC_FIXER_TIMEOUT=3 ARC_T3_IDLE_GRACE=2 ARC_T3_IDLE_POLL=1 "$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "a T3 thread still busy after the grace period fails the build step" test "$(run_state status)/$(run_state failed_step)/$(run_state last_exit_code)" = "failed/build/125"
check "a still-busy T3 thread stops the run before another update or fixer" test "$(count "$CTL/update-calls")/$(grep -c '|thread start' "$CTL/t3-calls")" = "1/1"
check "a still-busy T3 thread sends a high alert" grep -q $'^high\tArc Alive fixer thread still running in T3' "$WORK/notify.log"
echo ok > "$CTL/t3-mode"
ARC_T3_IDLE_GRACE=2 ARC_T3_IDLE_POLL=1 "$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "a retried run waits for a fixer thread left running and refuses to update" test "$(run_state last_exit_code)/$(count "$CTL/update-calls")/$(grep -c '|thread start' "$CTL/t3-calls")" = "125/1/1"
check "the refusal names the busy thread" grep -q 'T3 fixer thread(s) thr-test-1 are still running' "$RUN/logs/build.log"
echo completed > "$CTL/t3-thread-status"
ARC_T3_IDLE_GRACE=2 ARC_T3_IDLE_POLL=1 "$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "once the old thread stops the retried run fixes and finishes" test "$(run_state status)" = "done"
unset ARC_T3_BIN

echo "== claude token scope"
fresh
mkdir -p "$HOME/.arc-autorelease"
printf 'CLAUDE_CODE_OAUTH_TOKEN=tok-test-123\n' > "$HOME/.arc-autorelease/claude-token"
chmod 600 "$HOME/.arc-autorelease/claude-token"
rm -f "$STATE/token-check-at"
echo fail4-until-fixed > "$CTL/update-mode"
poll
wait_run_end || true
check "token run finishes" test "$(run_state status)" = "done"
check "the daily claude check gets the token" test "$(sort -u "$CTL/claude-health-token-seen")" = tok-test-123
check "the fixer claude call gets the token" test "$(sort -u "$CTL/claude-token-seen")" = tok-test-123
check "run.sh and its build steps do not inherit the token" test "$(sort -u "$CTL/update-token-seen")" = none
rm -f "$HOME/.arc-autorelease/claude-token"

echo "== notify status"
check "arc_notify returns a failed send and the throttle stamps only sends that worked" bash -c '
  source "$1/lib/common.sh"
  mkdir -p "$ARC_STATE_DIR"
  rm -f "$ARC_STATE_DIR/notified-status-test"
  ARC_NOTIFY_DRY_RUN=0 ARC_NTFY_TOPIC= arc_notify high title message 2>/dev/null && exit 1
  ARC_NOTIFY_DRY_RUN=0 ARC_NTFY_TOPIC= arc_notify_throttled status-test 3600 high title message 2>/dev/null && exit 1
  [[ ! -e "$ARC_STATE_DIR/notified-status-test" ]] || exit 1
  ARC_NOTIFY_DRY_RUN=1 arc_notify_throttled status-test 3600 high title message >/dev/null || exit 1
  [[ -s "$ARC_STATE_DIR/notified-status-test" ]]' _ "$P"

echo "== engine push after publish"
fresh
touch "$CTL/reject-engine-push"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "a rejected engine push fails after publishing" bash -c 'test "$(sed -n "s/^status=//p" "$1" | tail -1)/$(sed -n "s/^failed_step=//p" "$1" | tail -1)" = failed/engine_push && sed -n "s/^completed_steps=//p" "$1" | grep -q " publish$"' _ "$RUN/state"
check "no published notification before the engine push" test "$(notify_count 'Arc Alive 2026.49.0 published')" = 0
write_live "$VERSION"
poll
check "poll waits for retry_after before retrying the engine push" grep -q "published run for $VERSION waits [0-9]* more seconds before retrying its engine push" "$WORK/poll.out"
check "the waiting push does not launch a run" test ! -e "$RUN/launched-at"
rm -f "$CTL/reject-engine-push"
sed -i '' 's/^retry_after=.*/retry_after=1/' "$RUN/state"
poll
check "poll resumes the published run although the live manifest is current" grep -q "resumed the published run for $VERSION at engine_push" "$WORK/poll.out"
wait_run_end || true
check "the resumed run pushes the engine and finishes" test "$(run_state status)/$(remote_log | head -1)" = "done/Target Chromium $VERSION"
check "the resumed run does not publish again" test "$(count "$CTL/publish-calls")" = 1
check "the resumed run sends the published notification" test "$(notify_count 'Arc Alive 2026.49.0 published')" = 1
poll
check "after the push the current live manifest means no action" grep -q 'no action' "$WORK/poll.out"

fresh
touch "$CTL/reject-engine-push"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
rm -f "$CTL/reject-engine-push"
sed -i '' -e 's/^status=.*/status=in_progress/' -e 's/^retry_after=.*/retry_after=9999999999/' "$RUN/state"
write_live "$VERSION"
poll
check "a published run killed before its engine push is resumed" grep -q "resumed the published run for $VERSION at engine_push" "$WORK/poll.out"
wait_run_end || true
check "the killed published run finishes" test "$(run_state status)/$(remote_log | head -1)" = "done/Target Chromium $VERSION"

echo "== kill -9 recovery"
fresh
echo block > "$CTL/update-mode"
poll
for _ in $(seq 1 120); do [[ -f "$CTL/blocking" ]] && break; sleep 0.25; done
run_pid="$(cat "$STATE/run.lock/pid")"
orphan_pid="$(cat "$CTL/orphan-pid")"
check "run holds its own process group" test "$(cat "$STATE/run.lock/pgid")" = "$run_pid"
kill -KILL "$run_pid"
sleep 0.5
check "killed run leaves an orphaned build process" kill -0 "$orphan_pid"
check "killed run leaves a stale lock" test -d "$STATE/run.lock"
echo ok > "$CTL/update-mode"
gate12_before="$(count "$CTL/gate-12")"
poll
check "next poll launches a resumed run" grep -q 'launched run' "$WORK/poll.out"
check "stale lock recovery notifies" notified 'run was interrupted'
check "orphaned build process is stopped" bash -c '! kill -0 "$1" 2>/dev/null' _ "$orphan_pid"
wait_run_end || true
check "resumed run finishes" test "$(run_state status)" = "done"
check "resume skipped the completed pre-build gates" test "$(( $(count "$CTL/gate-12") - gate12_before ))" = 1
check "resume reran update_chromium.sh without --restart" bash -c 'tail -1 "$1" | grep -q "^$2 --official|ok|"' _ "$CTL/update-calls" "$VERSION"

echo "== timeout, T9 removal, retry"
fresh
echo hang > "$CTL/update-mode"
ARC_UPDATE_TIMEOUT=3 "$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
hang_pid="$(cat "$CTL/hang-pid" 2>/dev/null || echo 0)"
check "hung update times out with 124" test "$(run_state last_exit_code)" = 124
check "hung update process tree is killed" bash -c '! kill -0 "$1" 2>/dev/null' _ "$hang_pid"
echo ok > "$CTL/update-mode"
poll
check "failed run waits for retry_after" grep -q 'waits [0-9]* more seconds' "$WORK/poll.out"
sed -i '' 's/^retry_after=.*/retry_after=1/' "$RUN/state"
poll
check "failed run is retried after retry_after" grep -q 'launched run' "$WORK/poll.out"
wait_run_end || true
check "retried run finishes" test "$(run_state status)" = "done"

fresh
echo vanish > "$CTL/update-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "T9 removal mid-run pauses instead of failing for two hours" test "$(( $(run_state retry_after) - $(run_state failed_at) ))" = 0
check "T9 removal pause is a default notification" grep -q $'^default\tArc Alive autorelease paused: T9 SSD is gone' "$WORK/notify.log"
check "T9 removal does not start the fixer" test "$(count "$CTL/claude-calls")" = 0
mv "$WORK/T9.gone" "$WORK/T9"

echo "== owner coexistence"
fresh
seed_clone="$WORK/owner-pre"
rm -rf "$seed_clone"
git clone -q -b chromium-159-stable "$WORK/engine-remote.git" "$seed_clone"
echo pre >> "$seed_clone/OWNER-PRE"
git -C "$seed_clone" add OWNER-PRE
git -C "$seed_clone" commit -qm "Owner change before the run"
git -C "$seed_clone" push -q origin HEAD:chromium-159-stable
echo owner-push > "$CTL/update-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "engine sync fast-forwards to the owner's earlier push before building" grep -q '|owner-push|Owner change before the run|' "$CTL/update-calls"
check "run with an owner push during the build finishes" test "$(run_state status)" = "done"
check "engine push rebased onto the owner's commit" test "$(remote_log | head -2 | tr '\n' '|')" = "Target Chromium $VERSION|Owner change pushed during the build|"
check "owner commit kept (no force push)" git --git-dir="$WORK/engine-remote.git" merge-base --is-ancestor "$(git -C "$CTL/owner-clone" rev-parse HEAD)" chromium-159-stable

fresh
touch "$CTL/supersede-after-package"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "manual release elsewhere supersedes the run before publish" test "$(run_state status)" = superseded
check "superseded run never publishes" test "$(count "$CTL/publish-calls")" = 0
check "superseded run never pushes the engine" bash -c '! git --git-dir="$1" log --format=%s chromium-159-stable | grep -q "^Target Chromium"' _ "$WORK/engine-remote.git"
poll
check "poll sees the superseded target as current" grep -q 'no action' "$WORK/poll.out"

echo "== publish gating"
fresh
echo refuse > "$CTL/publish-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "publish refusal is urgent" grep -q $'^urgent\tArc Alive autorelease failed at publish' "$WORK/notify.log"
check "publish refusal reruns the post-build gates" bash -c '! grep -q "postbuild_gates" <<<"$(sed -n "s/^completed_steps=//p" "$1/state")"' _ "$RUN"

fresh
echo stable-only > "$CTL/publish-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "a stable-only publish finishes" test "$(run_state status)" = "done"
check "a stable-only publish sends a high alert with the reason" grep -q $'^high\tArc Alive 2026.49.0 published to stable only\t.*beta was left unchanged. Beta stays on release 2026.48.95 because its runtime 6 differs' "$WORK/notify.log"

fresh
echo rollback > "$CTL/publish-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "rollback pause is urgent with the exact reason" test "$(notify_count "publishing paused by active rollback; Chrome $VERSION not shipped")" = 2
check "rollback pause notifies on every retry" test "$(count "$CTL/publish-calls")" = 2
echo fail > "$CTL/publish-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "a later ordinary publish failure is not reported as a rollback pause" test "$(notify_count "publishing paused by active rollback; Chrome $VERSION not shipped")" = 2
check "a later ordinary publish failure is high" grep -q $'^high\tArc Alive autorelease failed at publish' "$WORK/notify.log"

fresh
echo burn-once > "$CTL/publish-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "one burned serial repackages and finishes" test "$(run_state status)" = "done"
check "one burned serial caused one repackage" test "$(count "$CTL/package-calls")/$(count "$CTL/publish-calls")" = "2/2"
check "repackage reran the post-build gates" test "$(count "$CTL/gate-20")" = 2

fresh
echo burn > "$CTL/publish-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "burned serials stop after two repackages" test "$(run_state status)/$(run_state failed_step)" = "failed/publish"
check "at most two repackages ran" test "$(count "$CTL/package-calls")/$(count "$CTL/publish-calls")" = "3/3"
check "repackage exhaustion notifies high" grep -q $'^high\tArc Alive autorelease failed at publish' "$WORK/notify.log"
rm -f "$CTL/publish-mode"

fresh
chmod -x "$P/gates/20-post.sh"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "non-executable required gate blocks publish" test "$(run_state failed_step)/$(count "$CTL/publish-calls")" = "postbuild_gates/0"
chmod +x "$P/gates/20-post.sh"

fresh
echo > "$ARC_ENGINE_REPO/stray-untracked-file"
echo fail4-until-fixed > "$CTL/update-mode"
"$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "untracked file in the release tree blocks the run" test "$(run_state status)/$(count "$CTL/publish-calls")" = "failed/0"
rm -f "$ARC_ENGINE_REPO/stray-untracked-file"

echo "== owner tree guard"
fresh
ARC_OWNER_ENGINE_REPO="$ARC_ENGINE_REPO" "$P/run.sh" "$VERSION" > "$WORK/run.out" 2>&1 || true
check "run refuses an owner tree" test "$(run_state failed_step)/$(count "$CTL/update-calls")" = "guard/0"
check "owner tree refusal is urgent" grep -q $'^urgent\tArc Alive autorelease failed at guard' "$WORK/notify.log"

echo "== config template"
template_defaults_match() {
  local names name template_value common_value mismatch=0
  names="$(sed -nE 's/^([A-Z0-9_]+)=.*/\1/p' "$SRC/config.example.env" | grep -v '^ARC_DIST_REPO$')"
  [[ "$(wc -w <<<"$names")" -ge 20 ]] || return 1
  for name in $names; do
    template_value="$(env -i HOME="$WORK/template-home" PATH=/usr/bin:/bin bash -c 'source "$1" && printf "%s" "${!2}"' _ "$SRC/config.example.env" "$name")"
    common_value="$(env -i HOME="$WORK/template-home" PATH=/usr/bin:/bin ARC_CONFIG=/nonexistent bash -c 'source "$1" && printf "%s" "${!2}"' _ "$SRC/lib/common.sh" "$name")"
    if [[ "$template_value" != "$common_value" ]]; then
      printf 'config template %s=%s, common.sh default %s\n' "$name" "$template_value" "$common_value" >&2
      mismatch=1
    fi
  done
  [[ "$mismatch" == 0 ]]
}
check "config template defaults match the defaults scripts use" template_defaults_match
check "config template follows a relocated T9" bash -c 'test "$(env -i HOME=/h PATH=/usr/bin:/bin ARC_T9=/Volumes/X bash -c "source \"\$1\" && echo \$ARC_ARC_ARCHIVE \$TART_HOME" _ "$1")" = "/Volumes/X/arc-archive/releases /Volumes/X/tart"' _ "$SRC/config.example.env"

echo
echo "$passes passed, $failures failed"
[[ "$failures" == 0 ]]
