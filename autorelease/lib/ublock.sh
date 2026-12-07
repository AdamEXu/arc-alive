# shellcheck shell=bash

arc_ublock_version_valid() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)+$ ]]
}

arc_ublock_version_cmp() {
  python3 - "$1" "$2" <<'PY'
import sys

def parts(value):
    if not value or any(not piece.isdigit() for piece in value.split('.')):
        raise SystemExit(2)
    return tuple(int(piece) for piece in value.split('.'))

try:
    left, right = parts(sys.argv[1]), parts(sys.argv[2])
except (ValueError, IndexError):
    raise SystemExit(2)
width = max(len(left), len(right))
left += (0,) * (width - len(left))
right += (0,) * (width - len(right))
print(1 if left > right else -1 if left < right else 0)
PY
}

arc_ublock_select_stable() {
  python3 - "$1" <<'PY'
import json, re, sys

try:
    data = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    raise SystemExit(1)
if isinstance(data, dict):
    data = [data]
if not isinstance(data, list):
    raise SystemExit(1)

def key(version):
    return tuple(int(piece) for piece in version.split('.'))

best = None
best_key = ()
for release in data:
    if not isinstance(release, dict) or release.get('draft') or release.get('prerelease'):
        continue
    version = str(release.get('tag_name') or '')
    if not re.fullmatch(r'\d+(?:\.\d+)+', version):
        continue
    asset_name = f'uBlock0_{version}.chromium.zip'
    asset = next((item for item in release.get('assets') or []
                  if isinstance(item, dict) and item.get('name') == asset_name), None)
    if not asset or not asset.get('browser_download_url'):
        continue
    candidate = key(version)
    width = max(len(candidate), len(best_key))
    padded = best_key + (0,) * (width - len(best_key))
    candidate_padded = candidate + (0,) * (width - len(candidate))
    if best is None or candidate_padded > padded:
        best = (release, asset, version)
        best_key = candidate

if best is None:
    raise SystemExit(1)
release, asset, version = best
digest = str(asset.get('digest') or '')
if digest.startswith('sha256:'):
    digest = digest[len('sha256:'):]
print(json.dumps({
    'version': version,
    'asset_name': asset['name'],
    'url': asset['browser_download_url'],
    'digest': digest,
    'release_url': release.get('html_url') or '',
    'published_at': release.get('published_at') or '',
}, sort_keys=True))
PY
}

arc_ublock_verify_download() {
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import hashlib, json, sys, zipfile

path, expected_version, root, expected_sha = sys.argv[1:]
try:
    digest = hashlib.sha256()
    with open(path, 'rb') as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b''):
            digest.update(chunk)
    actual = digest.hexdigest()
    if actual != expected_sha:
        raise SystemExit(f'error: {path} SHA-256 {actual} differs from the pin {expected_sha}')
    manifest_name = root.rstrip('/') + '/manifest.json'
    with zipfile.ZipFile(path) as archive:
        try:
            manifest = json.loads(archive.read(manifest_name).decode('utf-8'))
        except KeyError:
            raise SystemExit(f'error: {path} has no {manifest_name}')
except (OSError, zipfile.BadZipFile, ValueError) as exc:
    raise SystemExit(f'error: could not verify {path}: {exc}')
version = str(manifest.get('version') or '')
if version != expected_version:
    raise SystemExit(f'error: bundled manifest version {version or "missing"} does not match {expected_version}')
print(json.dumps({'version': version, 'name': manifest.get('name') or '', 'sha256': actual}, sort_keys=True))
PY
}
