#!/usr/bin/env python3
import argparse
import concurrent.futures
import os
import re
import stat
import subprocess
import sys
import tempfile

ALLOWED_UNTRACKED = {'arc', 'buildtools/reclient_cfgs/reproxy.cfg'}
GIT_ENV = dict(os.environ, GIT_OPTIONAL_LOCKS='0')


class TreeError(Exception):
    pass


def run(args, cwd=None, data=None):
    return subprocess.run(args, cwd=cwd, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=GIT_ENV)


def is_finder_artifact(path):
    name = os.path.basename(path.rstrip('/'))
    return name == '.DS_Store' or name.startswith('._')


def porcelain(repo, *extra):
    r = run(['git', '-C', repo, 'status', '--porcelain', '-z', '--ignore-submodules=all', *extra])
    if r.returncode:
        raise TreeError('git status failed in %s: %s' % (repo, r.stderr.decode(errors='replace').strip()[:200]))
    fields = r.stdout.decode('utf-8', errors='surrogateescape').split('\0')
    entries = []
    i = 0
    while i < len(fields):
        field = fields[i]
        i += 1
        if not field:
            continue
        code, path = field[:2], field[3:]
        entries.append((code, path))
        if code[0] in 'RC':
            i += 1
    return entries


def remove_finder_artifacts(repo, owned_roots, paths):
    removed = 0
    for rel in paths:
        full = os.path.join(repo, rel)
        real = os.path.realpath(full)
        if not any(real == root or real.startswith(root + os.sep) for root in owned_roots):
            raise TreeError('refusing to delete %s outside the pipeline-owned trees' % full)
        st = os.lstat(full)
        if not stat.S_ISREG(st.st_mode):
            raise TreeError('Finder artifact is not a regular file: %s' % full)
        os.remove(full)
        removed += 1
    return removed


def untracked(repo, owned_roots):
    others = []
    artifacts = []
    for code, path in porcelain(repo, '--untracked-files=all'):
        if code != '??':
            continue
        (artifacts if is_finder_artifact(path) else others).append(path)
    return others, remove_finder_artifacts(repo, owned_roots, artifacts)


def gclient_repos(chromium):
    entries_file = os.path.join(os.path.dirname(chromium), '.gclient_entries')
    if not os.path.isfile(entries_file):
        raise TreeError('.gclient_entries missing beside %s' % chromium)
    scope = {}
    exec(compile(open(entries_file).read(), entries_file, 'exec'), scope)
    root = os.path.dirname(chromium)
    repos = []
    for path, url in scope.get('entries', {}).items():
        if not url or ':' in path:
            continue
        full = os.path.join(root, path)
        if os.path.exists(os.path.join(full, '.git')):
            repos.append(os.path.realpath(full))
    if os.path.realpath(chromium) not in repos:
        raise TreeError('.gclient_entries does not list %s' % chromium)
    return repos


def parse_patches(engine):
    patch_dir = os.path.join(engine, 'chromium-patches')
    patches = sorted(os.path.join(patch_dir, n) for n in os.listdir(patch_dir) if n.endswith('.patch'))
    if not patches:
        raise TreeError('no chromium patches found in %s' % patch_dir)
    entries = []
    for patch in patches:
        text = open(patch, 'rb').read()
        starts = [m.start() for m in re.finditer(br'(?m)^diff --git ', text)] + [len(text)]
        for i in range(len(starts) - 1):
            part = text[starts[i]:starts[i + 1]]
            m = re.search(br'(?m)^\+\+\+ b/(.+)$', part)
            if not m:
                raise TreeError('patch entry without +++ in ' + patch)
            entries.append((patch, m.group(1).decode().strip(), part))
    return entries


def repo_of(chromium, path):
    probe = os.path.join(chromium, os.path.dirname(path)) or chromium
    while not os.path.isdir(probe):
        parent = os.path.dirname(probe)
        if parent == probe:
            raise TreeError('no directory for ' + path)
        probe = parent
    r = run(['git', '-C', probe, 'rev-parse', '--show-toplevel'])
    if r.returncode:
        raise TreeError('no git repository for ' + path)
    repo = os.path.realpath(r.stdout.decode().strip())
    return repo, os.path.relpath(os.path.join(os.path.realpath(chromium), path), repo)


def tracked_changes(repo):
    return repo, {path for code, path in porcelain(repo, '--untracked-files=no')}


def check_engine(engine, owned_roots):
    changed = [(code, path) for code, path in porcelain(engine, '--untracked-files=all')]
    artifacts = [path for code, path in changed if code == '??' and is_finder_artifact(path)]
    removed = remove_finder_artifacts(engine, owned_roots, artifacts)
    rest = [path for code, path in changed if not (code == '??' and is_finder_artifact(path))]
    if rest:
        raise TreeError('release engine worktree is not clean: %s' % rest[0])
    return removed


def check_chromium(engine, chromium, owned_roots, workers):
    entries = parse_patches(engine)
    files = sorted({path for _, path, _ in entries})
    repo_for, rel_for = {}, {}
    for path in files:
        repo_for[path], rel_for[path] = repo_of(chromium, path)
    allowed = {}
    for path in files:
        allowed.setdefault(repo_for[path], set()).add(rel_for[path])
    repos = set(gclient_repos(chromium)) | set(allowed)
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        results = dict(pool.map(tracked_changes, sorted(repos)))
    for repo in sorted(repos):
        rels = allowed.get(repo, set())
        extra = results[repo] - rels
        missing = rels - results[repo]
        if extra:
            raise TreeError('changes outside the patch set in %s: %s' % (repo, sorted(extra)[0]))
        if missing:
            raise TreeError('patched file has no working-tree change in %s: %s' % (repo, sorted(missing)[0]))
    removed = 0
    for repo in sorted(allowed):
        others, count = untracked(repo, owned_roots)
        removed += count
        others = [p for p in others if p not in ALLOWED_UNTRACKED]
        if others:
            raise TreeError('untracked files in %s: %s' % (repo, others[0]))

    link = os.path.join(chromium, 'arc')
    if os.path.islink(link):
        target = os.path.realpath(link)
        expected = os.path.realpath(os.path.join(engine, 'engine'))
        if target != expected:
            raise TreeError('src/arc points at %s, not %s' % (target, expected))

    parts_for = {}
    for patch, path, part in entries:
        parts_for.setdefault(path, []).append((patch, part))
    for path in files:
        repo, rel = repo_for[path], rel_for[path]
        r = run(['git', '-C', repo, 'show', 'HEAD:' + rel])
        if r.returncode:
            raise TreeError('no HEAD content for ' + path)
        current_path = os.path.join(chromium, path)
        if not os.path.isfile(current_path):
            raise TreeError('patched file missing: ' + path)
        with tempfile.TemporaryDirectory() as td:
            target = os.path.join(td, path)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, 'wb') as f:
                f.write(r.stdout)
            for patch, part in parts_for[path]:
                a = subprocess.run(['git', 'apply'], cwd=td, input=part, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                if a.returncode:
                    raise TreeError('%s does not apply to HEAD plus the earlier patches for %s: %s'
                                    % (os.path.basename(patch), path, a.stderr.decode(errors='replace')[:160]))
            with open(target, 'rb') as f:
                patched = f.read()
        with open(current_path, 'rb') as f:
            if f.read() != patched:
                raise TreeError('working-tree content differs from HEAD plus the committed patches: ' + path)
    return len(entries), len(files), len(repos), removed


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--engine', required=True)
    parser.add_argument('--chromium', required=True)
    parser.add_argument('--workers', type=int, default=6)
    args = parser.parse_args()
    engine = os.path.realpath(args.engine)
    chromium = os.path.realpath(args.chromium)
    owned_roots = [engine, os.path.dirname(chromium)]
    try:
        removed = check_engine(engine, owned_roots)
        entries, files, repos, removed_chromium = check_chromium(engine, chromium, owned_roots, args.workers)
    except TreeError as e:
        print('GATE-FAIL: %s' % e)
        return 1
    print('%d patch entries across %d files verified; %d git repositories have no other tracked changes; removed %d Finder artifacts'
          % (entries, files, repos, removed + removed_chromium))
    return 0


if __name__ == '__main__':
    sys.exit(main())
