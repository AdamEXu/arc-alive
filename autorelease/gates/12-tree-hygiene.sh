#!/bin/bash
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
gate_init "$@"

main() {
  local engine_real chromium_real live_engine_real live_chromium_real upstream expected_upstream status engine_env
  require_dir "$ARC_ENGINE_REPO" "release engine worktree missing: $ARC_ENGINE_REPO"
  require_dir "$ARC_CHROMIUM_SRC" "release Chromium checkout missing: $ARC_CHROMIUM_SRC"
  engine_real="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ARC_ENGINE_REPO")"
  chromium_real="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ARC_CHROMIUM_SRC")"
  live_engine_real="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ARC_T9/projects/arc-alive")"
  live_chromium_real="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ARC_T9/chromium/src")"
  [ "$engine_real" != "$live_engine_real" ] || die "ARC_ENGINE_REPO is the owner's live engine clone"
  [ "$chromium_real" != "$live_chromium_real" ] || die "ARC_CHROMIUM_SRC is the owner's live Chromium checkout"
  engine_env="$ARC_ENGINE_REPO/scripts/env.local.sh"
  if [ -f "$engine_env" ] && grep -E '/Volumes/T9/projects/arc-alive([^-]|$)|/Volumes/T9/chromium/src([^/]|$)' "$engine_env" >/dev/null 2>&1; then
    die "$engine_env references the owner's live trees"
  fi
  status="$(git -C "$ARC_ENGINE_REPO" status --porcelain 2>&1)" || die "git status failed in $ARC_ENGINE_REPO"
  [ -z "$status" ] || die "release engine worktree is not clean: $(printf '%s' "$status" | head -n 1)"
  upstream="$(git -C "$ARC_ENGINE_REPO" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null)" || die "release engine branch has no upstream"
  expected_upstream="origin/chromium-$(target_milestone)-stable"
  [ "$upstream" = "$expected_upstream" ] || die "release engine upstream is $upstream, expected $expected_upstream"
  python3 - "$ARC_ENGINE_REPO" "$ARC_CHROMIUM_SRC" <<'PY' || die "release Chromium tree differs from the committed patch set"
import os
import re
import subprocess
import sys
import tempfile

engine, chromium = map(os.path.realpath, sys.argv[1:3])
patch_dir = os.path.join(engine, 'chromium-patches')
patches = sorted(os.path.join(patch_dir, n) for n in os.listdir(patch_dir) if n.endswith('.patch'))
if not patches:
    raise SystemExit('no chromium patches found')

def run(args, cwd=None, data=None):
    return subprocess.run(args, cwd=cwd, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

entries = []
for patch in patches:
    text = open(patch, 'rb').read()
    starts = [m.start() for m in re.finditer(br'(?m)^diff --git ', text)] + [len(text)]
    for i in range(len(starts) - 1):
        part = text[starts[i]:starts[i + 1]]
        m = re.search(br'(?m)^\+\+\+ b/(.+)$', part)
        if not m:
            raise SystemExit('patch entry without +++ in ' + patch)
        path = m.group(1).decode().strip()
        entries.append((patch, path, part))

files = sorted({path for _, path, _ in entries})
repo_for = {}
rel_for = {}
for path in files:
    probe = os.path.join(chromium, os.path.dirname(path)) or chromium
    while not os.path.isdir(probe):
        parent = os.path.dirname(probe)
        if parent == probe:
            raise SystemExit('no directory for ' + path)
        probe = parent
    r = run(['git', '-C', probe, 'rev-parse', '--show-toplevel'])
    if r.returncode:
        raise SystemExit('no git repository for ' + path)
    repo = os.path.realpath(r.stdout.decode().strip())
    repo_for[path] = repo
    rel_for[path] = os.path.relpath(os.path.join(chromium, path), repo)

allowed = {}
for path in files:
    allowed.setdefault(repo_for[path], set()).add(rel_for[path])
for repo, rels in sorted(allowed.items()):
    r = run(['git', '-C', repo, 'status', '--porcelain', '--untracked-files=no', '--ignore-submodules=all'])
    if r.returncode:
        raise SystemExit('git status failed in ' + repo)
    changed = set()
    for line in r.stdout.decode(errors='replace').splitlines():
        if len(line) > 3:
            changed.add(line[3:])
    extra = changed - rels
    missing = rels - changed
    if extra:
        raise SystemExit('changes outside the patch set in %s: %s' % (repo, sorted(extra)[0]))
    if missing:
        raise SystemExit('patched file has no working-tree change in %s: %s' % (repo, sorted(missing)[0]))
    r = run(['git', '-C', repo, 'status', '--porcelain', '--ignore-submodules=all'])
    untracked = []
    for line in r.stdout.decode(errors='replace').splitlines():
        if line.startswith('?? '):
            name = line[3:]
            if name in ('arc', 'buildtools/reclient_cfgs/reproxy.cfg'):
                continue
            untracked.append(name)
    if untracked:
        raise SystemExit('untracked files in %s: %s' % (repo, untracked[0]))

link = os.path.join(chromium, 'arc')
if os.path.islink(link):
    target = os.path.realpath(link)
    expected = os.path.realpath(os.path.join(engine, 'engine'))
    if target != expected:
        raise SystemExit('src/arc points at %s, not %s' % (target, expected))

for patch, path, part in entries:
    repo = repo_for[path]
    rel = rel_for[path]
    r = run(['git', '-C', repo, 'show', 'HEAD:' + rel])
    if r.returncode:
        raise SystemExit('no HEAD content for ' + path)
    original = r.stdout
    current_path = os.path.join(chromium, path)
    if not os.path.isfile(current_path):
        raise SystemExit('patched file missing: ' + path)
    with tempfile.TemporaryDirectory() as td:
        target = os.path.join(td, path)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, 'wb') as f:
            f.write(original)
        r = subprocess.run(['git', 'apply'], cwd=td, input=part, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if r.returncode:
            raise SystemExit('patch does not apply to HEAD for ' + path + ': ' + r.stderr.decode(errors='replace')[:160])
        with open(target, 'rb') as f:
            patched = f.read()
    with open(current_path, 'rb') as f:
        current = f.read()
    if current != patched:
        raise SystemExit('working-tree content differs from HEAD plus committed patch: ' + path)
print('%d patch entries across %d files verified' % (len(entries), len(files)))
PY
}

gate_finish main pre
