#!/bin/bash
# shellcheck disable=SC2016,SC2329
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/arc-publish-flow.XXXXXX")"
KEEP="${ARC_PUBLISH_TEST_KEEP:-0}"
cleanup() {
  status=$?
  if [ "$status" -eq 0 ] && [ "$KEEP" != 1 ]; then
    rm -rf "$WORK"
  else
    echo "test files kept at $WORK" >&2
  fi
}
trap cleanup EXIT

if [ -f "$HOME/.arc-autorelease/config.env" ]; then
  echo "refusing to run: $HOME/.arc-autorelease/config.env would point publish.sh at a real checkout" >&2
  exit 1
fi
[ -f "$HOME/.arc-alive-release/release.ed25519.json" ] || { echo "release key file is missing" >&2; exit 1; }
CACHE_DIR="$HOME/.cache/arc-alive-autorelease-tests"

echo "preparing a local origin and distribution clone"
git clone --quiet --bare https://github.com/AdamEXu/arc-alive.git "$WORK/origin.git"
git clone --quiet "$WORK/origin.git" "$WORK/dist"
git clone --quiet "$WORK/origin.git" "$WORK/owner"
for repo in "$WORK/dist" "$WORK/owner"; do
  git -C "$repo" config user.name "Publish Flow Test"
  git -C "$repo" config user.email "publish-flow-test@example.invalid"
done

PIPELINE="$WORK/pipeline/autorelease"
mkdir -p "$PIPELINE/lib" "$PIPELINE/gates" "$WORK/bin"
cp "$ROOT/autorelease/publish.sh" "$ROOT/autorelease/verify-live.sh" "$ROOT/autorelease/rollback.sh" "$PIPELINE/"
cp "$ROOT/autorelease/lib/release-meta.sh" "$PIPELINE/lib/"
printf '20-publish-test\n' > "$PIPELINE/gates/REQUIRED"
cp "$ROOT/autorelease/tests/publish/fake-github.py" "$WORK/bin/gh"
cp "$ROOT/autorelease/tests/publish/fake-github.py" "$WORK/bin/curl"
chmod +x "$WORK/bin/gh" "$WORK/bin/curl"
export FAKE_GITHUB_STATE="$WORK/github.json" FAKE_GITHUB_ORIGIN="$WORK/origin.git"

FIXTURE_INFO="$(git -C "$WORK/origin.git" show main:docs/update/v1/stable.payload.json | jq -c '.release.engine as $serial | .engines[] | select(.serial == $serial) | {tag: "engine-\(.serial)", name: (.asset.urls[0] | split("/") | last), sha256: .asset.sha256}')"
FIXTURE_NAME="$(jq -r '.name' <<<"$FIXTURE_INFO")"
FIXTURE_SHA="$(jq -r '.sha256' <<<"$FIXTURE_INFO")"
mkdir -p "$CACHE_DIR"
if [ ! -f "$CACHE_DIR/$FIXTURE_NAME" ]; then
  echo "downloading current engine asset $FIXTURE_NAME with gh"
  gh release download "$(jq -r '.tag' <<<"$FIXTURE_INFO")" --repo AdamEXu/arc-alive --pattern "$FIXTURE_NAME" --dir "$CACHE_DIR"
fi
[ "$(shasum -a 256 "$CACHE_DIR/$FIXTURE_NAME" | awk '{print $1}')" = "$FIXTURE_SHA" ] || { echo "fixture sha256 mismatch" >&2; exit 1; }

make_run() {
  local run_dir="$1" serial="$2" revision="$3"
  mkdir -p "$run_dir/gates" "$run_dir/assets"
  python3 - "$WORK/dist/docs/update/v1/stable.json" "$run_dir" "$serial" "$revision" <<'PY'
import base64, json, os, sys
manifest_path, run_dir, serial, revision = sys.argv[1:]
payload = json.loads(base64.b64decode(json.load(open(manifest_path))["payload"]))
current = next(item for item in payload["engines"] if int(item["serial"]) == int(payload["release"]["engine"]))
engine = json.loads(json.dumps(current))
engine["serial"] = int(serial)
engine["name"] = f"{current['chromium']}-r{revision}"
engine["same_profile_as"] = [int(current["serial"])] + [int(x) for x in current.get("same_profile_as", [])]
asset_name = f"ArcCore-{engine['name']}-arm64.zip"
url = f"https://github.com/AdamEXu/arc-alive/releases/download/engine-{serial}/{asset_name}"
engine["asset"]["urls"] = [url]
json.dump(engine, open(os.path.join(run_dir, "engine.json"), "w"), indent=2, sort_keys=True)
release = {
    "engine_serial": int(serial), "engine_name": engine["name"], "release_id": "2026.01.0",
    "release_sequence": 1, "release_build": 100001, "release_title": "Arc Alive 2026.01.0",
    "runtime_serial": int(payload["release"]["runtime"]),
    "runtime_version": next(item for item in payload["runtimes"] if int(item["serial"]) == int(payload["release"]["runtime"]))["version"],
    "asset_name": asset_name, "asset_url": url, "asset_path_in_run": f"assets/{asset_name}",
    "github_tag": f"engine-{serial}", "github_release_name": f"Engine {serial} (Chromium {engine['name']})",
    "github_release_body": "publish flow test fixture",
    "notes_markdown": "## What's new\n\n- **Publish flow test fixture.**",
    "notes_url": "https://arc.axu.dev/release-notes/2026.01.0.html", "rollout_percent": 100,
}
json.dump(release, open(os.path.join(run_dir, "release.json"), "w"), indent=2, sort_keys=True)
PY
  [ "$(jq -r '.asset.sha256' "$run_dir/engine.json")" = "$FIXTURE_SHA" ] || { echo "fixture engine.json does not describe the cached asset" >&2; exit 1; }
  ln -f "$CACHE_DIR/$FIXTURE_NAME" "$run_dir/assets/$(jq -r '.asset_name' "$run_dir/release.json")"
  ln -f "$CACHE_DIR/$FIXTURE_NAME" "$run_dir/engine-asset.zip"
  printf '%s\n' "$FIXTURE_SHA" > "$run_dir/build-id"
  printf '%s\n' "$FIXTURE_SHA" > "$run_dir/gates/20-publish-test.pass"
}

run_publish() {
  local status=0
  PATH="$WORK/bin:$PATH" ARC_DIST_REPO="${DIST:-$WORK/dist}" ARC_GH_REPO="AdamEXu/arc-alive" ARC_RELEASE_KEY_DIR="$HOME/.arc-alive-release" \
    ARC_VERIFY_TIMEOUT=30 ARC_VERIFY_INTERVAL=1 ARC_WORKFLOW_TIMEOUT=30 \
    "$PIPELINE/publish.sh" "$1" > "$WORK/last-publish.log" 2>&1 || status=$?
  return "$status"
}

run_publish_status() {
  local status=0
  run_publish "$1" || status=$?
  printf '%s\n' "$status"
}

failures=0
check() {
  if eval "$2"; then
    echo "ok $1"
  else
    echo "FAIL $1" >&2
    tail -n 20 "$WORK/last-publish.log" >&2 || true
    failures=1
  fi
}

origin_engine() {
  git -C "$WORK/origin.git" show "main:docs/update/v1/$1.payload.json" | jq -r '.release.engine'
}

RUN1="$WORK/run1"
make_run "$RUN1" 2026120190 90
START_BUILD="$(git -C "$WORK/origin.git" show main:docs/update/v1/stable.payload.json | jq -r '.release.build')"

echo "scenario: burned immutable engine serial"
python3 - "$FAKE_GITHUB_STATE" <<'PY'
import json, sys
with open(sys.argv[1], "w") as handle:
    json.dump({"next_id": 2, "releases": [{"id": 1, "tag_name": "engine-2026120190", "draft": False, "immutable": True, "assets": []}]}, handle)
PY
check "an immutable release without the asset exits 5" '[ "$(run_publish_status "$RUN1")" = 5 ]'
check "the burned serial error asks for repackaging" 'grep -q "must be repackaged" "$WORK/last-publish.log"'
rm -f "$FAKE_GITHUB_STATE"

echo "scenario: fresh publish"
check "fresh publish exits 0" 'run_publish "$RUN1"'
check "origin targets the new engine on stable" '[ "$(origin_engine stable)" = 2026120190 ]'
check "origin targets the new engine on beta" '[ "$(origin_engine beta)" = 2026120190 ]'
check "release is published, immutable and carries the asset" \
  '[ "$(jq -r ".releases[] | select(.tag_name == \"engine-2026120190\") | \"\(.draft) \(.immutable) \(.assets | length)\"" "$FAKE_GITHUB_STATE")" = "false true 1" ]'
check "release id was recomputed from origin" '[ "$(jq -r .release_id "$RUN1/release.json")" != 2026.01.0 ]'
check "build follows the published build" '[ "$(jq -r .release_build "$RUN1/release.json")" = "$((START_BUILD + 1))" ]'
check "publish-release-id names the release" '[ "$(cat "$RUN1/publish-release-id")" = "$(jq -r .release_id "$RUN1/release.json")" ]'
check "release notes page was committed" 'git -C "$WORK/origin.git" cat-file -e "main:docs/release-notes/$(jq -r .release_id "$RUN1/release.json").html"'

echo "scenario: rerun after success"
HEAD1="$(git -C "$WORK/origin.git" rev-parse main)"
check "rerun exits 0" 'run_publish "$RUN1"'
check "rerun detects the existing publication" 'grep -q "mode: already-published" "$WORK/last-publish.log"'
check "rerun made no new commit" '[ "$(git -C "$WORK/origin.git" rev-parse main)" = "$HEAD1" ]'

echo "scenario: interrupted docs write, then the owner publishes, then a push conflict"
RUN2="$WORK/run2"
make_run "$RUN2" 2026120191 91
printf 'garbage\n' > "$WORK/dist/docs/update/v1/beta.json"
printf 'partial\n' > "$WORK/dist/docs/release-notes/2026.48.99.html"
printf 'docs-writing\n' > "$RUN2/publish-state"
git -C "$WORK/owner" pull --quiet
printf '\nowner change\n' >> "$WORK/owner/README.md"
git -C "$WORK/owner" commit --quiet -am "Owner change"
git -C "$WORK/owner" push --quiet origin main
cat > "$WORK/origin.git/hooks/pre-receive" <<EOF
#!/bin/bash
if [ -f "$WORK/reject-push" ]; then
  echo "rejected for test" >&2
  exit 1
fi
EOF
chmod +x "$WORK/origin.git/hooks/pre-receive"
touch "$WORK/reject-push"
check "publish with rejected push fails" '! run_publish "$RUN2"'
check "partial docs were discarded before signing" '[ ! -e "$WORK/dist/docs/release-notes/2026.48.99.html" ]'
check "stale checkout was fast-forwarded" 'git -C "$WORK/dist" merge-base --is-ancestor "$(git -C "$WORK/owner" rev-parse HEAD)" HEAD'
check "unpushed publish commit is left for resume" '[ "$(git -C "$WORK/dist" rev-list --count origin/main..HEAD)" = 1 ]'
rm -f "$WORK/reject-push"
git -C "$WORK/owner" pull --quiet
printf '\nsecond owner change\n' >> "$WORK/owner/README.md"
git -C "$WORK/owner" commit --quiet -am "Second owner change"
git -C "$WORK/owner" push --quiet origin main
OWNER_HEAD="$(git -C "$WORK/owner" rev-parse HEAD)"
check "resume after origin moved exits 0" 'run_publish "$RUN2"'
check "stale publish commit was discarded and re-signed" 'grep -q "discarding it to re-sign" "$WORK/last-publish.log"'
check "new publish commit sits on the owner commit" '[ "$(git -C "$WORK/origin.git" rev-parse main^)" = "$OWNER_HEAD" ]'
check "origin targets the second engine" '[ "$(origin_engine stable)" = 2026120191 ] && [ "$(origin_engine beta)" = 2026120191 ]'
check "second build follows the first" '[ "$(jq -r .release_build "$RUN2/release.json")" = "$((START_BUILD + 2))" ]'
check "second release id differs from the first" '[ "$(jq -r .release_id "$RUN2/release.json")" != "$(jq -r .release_id "$RUN1/release.json")" ]'

echo "scenario: an older run cannot publish over a newer engine"
RUN3="$WORK/run3"
make_run "$RUN3" 2026120180 80
check "older engine is refused" '! run_publish "$RUN3" && grep -q "already targets newer engine" "$WORK/last-publish.log"'

git clone --quiet --bare "$WORK/origin.git" "$WORK/split-origin.git"
cp "$FAKE_GITHUB_STATE" "$WORK/split-github.json"

echo "scenario: manual rollback, then the next release"
run_rollback() {
  PATH="$WORK/bin:$PATH" ARC_DIST_REPO="$WORK/dist" ARC_GH_REPO="AdamEXu/arc-alive" ARC_RELEASE_KEY_DIR="$HOME/.arc-alive-release" \
    ARC_VERIFY_TIMEOUT=30 ARC_VERIFY_INTERVAL=1 ARC_WORKFLOW_TIMEOUT=30 \
    "$PIPELINE/rollback.sh" "$1" > "$WORK/last-publish.log" 2>&1
}
origin_payload() {
  git -C "$WORK/origin.git" show "main:docs/update/v1/$1.payload.json"
}
BUILD_BEFORE_ROLLBACK="$(origin_payload stable | jq -r '.release.build')"
check "rollback exits 0" 'run_rollback "$RUN2"'
check "rollback directive points at the previous engine" '[ "$(origin_payload stable | jq -c .rollback)" = "{\"from\":2026120191,\"to\":2026120190}" ] && [ "$(origin_payload beta | jq -c .rollback)" = "{\"from\":2026120191,\"to\":2026120190}" ]'
check "rollback keeps the release id and bumps the build" '[ "$(origin_payload stable | jq -r .release.id)" = "$(jq -r .release_id "$RUN2/release.json")" ] && [ "$(origin_payload stable | jq -r .release.build)" = "$((BUILD_BEFORE_ROLLBACK + 1))" ]'
check "rollback rerun is idempotent" 'HEAD_R="$(git -C "$WORK/origin.git" rev-parse main)" && run_rollback "$RUN2" && [ "$(git -C "$WORK/origin.git" rev-parse main)" = "$HEAD_R" ]'
RUN4="$WORK/run4"
make_run "$RUN4" 2026120192 92
HEAD_R="$(git -C "$WORK/origin.git" rev-parse main)"
check "publishing over an active rollback exits 6" 'status=0; run_publish "$RUN4" || status=$?; [ "$status" = 6 ] && grep -q "carries a rollback directive from engine 2026120191" "$WORK/last-publish.log"'
check "refused publish created no release and no commit" '[ "$(git -C "$WORK/origin.git" rev-parse main)" = "$HEAD_R" ] && [ -z "$(jq -r ".releases[] | select(.tag_name == \"engine-2026120192\") | .id" "$FAKE_GITHUB_STATE")" ]'

echo "scenario: beta on a newer runtime than stable"
export FAKE_GITHUB_ORIGIN="$WORK/split-origin.git" FAKE_GITHUB_STATE="$WORK/split-github.json"
git clone --quiet "$WORK/split-origin.git" "$WORK/split-dist"
git clone --quiet "$WORK/split-origin.git" "$WORK/split-owner"
for repo in "$WORK/split-dist" "$WORK/split-owner"; do
  git -C "$repo" config user.name "Publish Flow Test"
  git -C "$repo" config user.email "publish-flow-test@example.invalid"
done
SPLIT="$WORK/split-fixture"
mkdir -p "$SPLIT"
python3 - "$WORK/split-owner/docs/update/v1/beta.payload.json" "$SPLIT" <<'PY'
import json, os, sys
payload = json.load(open(sys.argv[1]))
work = sys.argv[2]
release = payload["release"]
engine = next(item for item in payload["engines"] if int(item["serial"]) == int(release["engine"]))
runtime = dict(next(item for item in payload["runtimes"] if int(item["serial"]) == int(release["runtime"])))
runtime["serial"] = int(release["runtime"]) + 1
runtime["version"] = "9.9.0"
json.dump(engine, open(os.path.join(work, "engine.json"), "w"))
json.dump(runtime, open(os.path.join(work, "runtime.json"), "w"))
open(os.path.join(work, "notes.md"), "w").write("## What's new\n\n- **Beta runtime preview fixture.**\n")
json.dump({
    "channel": "beta",
    "release": {
        "id": "2026.48.95", "sequence": int(release["build"]) - 100000 + 1, "title": "Arc Alive 2026.48.95",
        "notes_html_file": os.path.join(work, "notes.md"), "notes_url": "https://arc.axu.dev/release-notes/2026.48.95.html",
        "engine": int(release["engine"]), "runtime": runtime["serial"], "rollout_percent": 100, "critical": False,
    },
    "engine_assets": [{"metadata": os.path.join(work, "engine.json"), "urls": engine["asset"]["urls"]}],
    "runtime_assets": [{"metadata": os.path.join(work, "runtime.json"), "urls": runtime["asset"]["urls"]}],
}, open(os.path.join(work, "description.json"), "w"), indent=2)
PY
"$WORK/split-owner/scripts/manifest.sh" update --description "$SPLIT/description.json" \
  --existing "$WORK/split-owner/docs/update/v1/beta.json" --delegation "$HOME/.arc-alive-release/delegation.json" \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" --output "$WORK/split-owner/docs/update/v1/beta.json" > /dev/null 2> "$SPLIT/sign.log"
"$WORK/split-owner/scripts/publish-plan.sh" --envelope "$WORK/split-owner/docs/update/v1/beta.json" \
  --payload "$WORK/split-owner/docs/update/v1/beta.payload.json" --notes-html "$SPLIT/notes.md" --output-dir "$WORK/split-owner" > /dev/null 2>> "$SPLIT/sign.log"
git -C "$WORK/split-owner" add -A docs
git -C "$WORK/split-owner" commit --quiet -m "Owner moves beta to a runtime preview"
git -C "$WORK/split-owner" push --quiet origin main
split_payload() { git -C "$WORK/split-origin.git" show "main:docs/update/v1/$1.payload.json"; }
BETA_BEFORE="$(split_payload beta | jq -c .release)"
STABLE_ENGINE_BEFORE="$(split_payload stable | jq -r .release.engine)"
RUN5="$WORK/run5"
make_run "$RUN5" 2026120193 93
check "split runtimes publish to stable only" 'DIST="$WORK/split-dist" run_publish "$RUN5"'
check "stable targets the new engine" '[ "$(split_payload stable | jq -r .release.engine)" = 2026120193 ] && [ "$STABLE_ENGINE_BEFORE" != 2026120193 ]'
check "beta is left unchanged" '[ "$(split_payload beta | jq -c .release)" = "$BETA_BEFORE" ]'
check "the publish commit says stable only" '[ "$(git -C "$WORK/split-origin.git" log -1 --format=%s main)" = "Publish Arc Alive $(jq -r .release_id "$RUN5/release.json") on stable" ]'
check "the skipped beta is recorded with the reason" 'grep -q "Beta stays on release 2026.48.95 because its runtime" "$RUN5/publish-skipped" && [ "$(cat "$RUN5/publish-channels")" = stable ]'
check "the new build stays above the beta build" '[ "$(jq -r .release_build "$RUN5/release.json")" -gt "$(jq -r .build <<<"$BETA_BEFORE")" ]'
check "split rerun detects the existing stable publication" 'DIST="$WORK/split-dist" run_publish "$RUN5" && grep -q "mode: already-published" "$WORK/last-publish.log"'

if [ "$failures" -eq 0 ]; then
  echo "publish flow test passed"
fi
exit "$failures"
