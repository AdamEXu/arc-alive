#!/usr/bin/env python3
import argparse
import base64
import hashlib
import json
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path, PurePosixPath

SMALL_ASSET_HASH_LIMIT = 32 * 1024 * 1024
ROLLBACK_ENGINE_SAMPLE_MODULUS = 4
GITHUB_RELEASE_PREFIX = "/AdamEXu/arc-alive/releases/download/"
USER_AGENT = "arc-alive-publish-verification/1"
INSTALL_SCRIPT_GENERATOR = Path(__file__).resolve().parent / "make-install-script.sh"
INSTALLER_ASSET_PATH = re.compile(r"^/AdamEXu/arc-alive/releases/download/(installer-[0-9]+\.[0-9]+\.[0-9]+)/Arc-Alive-Installer\.zip$")


class CheckFailure(Exception):
    pass


def fail(message):
    raise CheckFailure(message)


def parse_time(value, field):
    if not isinstance(value, str) or not value.endswith("Z"):
        fail(f"{field} is not strict RFC 3339 UTC")
    try:
        return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError:
        fail(f"{field} is not strict RFC 3339 UTC")


def format_time(value):
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def json_object_pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key {key}")
        result[key] = value
    return result


def read_json(data, label):
    try:
        value = json.loads(data, object_pairs_hook=json_object_pairs)
    except (json.JSONDecodeError, ValueError) as error:
        fail(f"{label} is not strict JSON: {error}")
    if not isinstance(value, dict):
        fail(f"{label} must be a JSON object")
    return value


def decode_envelope(path):
    try:
        data = path.read_bytes()
    except OSError as error:
        fail(f"cannot read {path}: {error}")
    envelope = read_json(data, f"manifest envelope {path}")
    payload_text = envelope.get("payload")
    if not isinstance(payload_text, str):
        fail(f"manifest envelope {path} has no payload string")
    try:
        payload_data = base64.b64decode(payload_text, validate=True)
    except ValueError as error:
        fail(f"manifest envelope {path} has invalid payload base64: {error}")
    payload = read_json(payload_data, f"signed payload in {path}")
    delegation_version = 0
    delegation_expires = None
    delegation_issued = None
    delegation = envelope.get("delegation")
    if isinstance(delegation, dict) and isinstance(delegation.get("payload"), str):
        try:
            delegation_data = base64.b64decode(delegation["payload"], validate=True)
            delegation_payload = read_json(delegation_data, f"delegation in {path}")
            delegation_version = int(delegation_payload.get("version", 0))
            delegation_expires = parse_time(delegation_payload.get("expires"), "delegation.expires")
            delegation_issued = parse_time(delegation_payload.get("issued"), "delegation.issued")
        except (ValueError, TypeError):
            pass
    return envelope, payload_data, payload, delegation_version, delegation_issued, delegation_expires


def run_client_verifier(tool, envelope_path, channel, root_keys, verify_time):
    command = [
        str(tool),
        "publish",
        "verify-envelope",
        "--envelope",
        str(envelope_path),
        "--channel",
        channel,
        "--at",
        format_time(verify_time),
    ]
    for key in root_keys:
        command.extend(["--root-public-key", key])
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=90, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        fail(f"client verifier could not run for {envelope_path}: {error}")
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        fail(f"client verifier rejected {envelope_path}: {detail}")
    try:
        verified = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        fail(f"client verifier returned invalid JSON for {envelope_path}: {error}")
    return verified


def validate_github_asset_url(url, context):
    if not isinstance(url, str):
        fail(f"asset URL in {context} is not a string")
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or parsed.netloc.lower() != "github.com" or not parsed.path.startswith(GITHUB_RELEASE_PREFIX):
        fail(f"asset URL in {context} is not an AdamEXu/arc-alive GitHub Release URL: {url}")
    if not PurePosixPath(parsed.path).name:
        fail(f"asset URL in {context} has no file name: {url}")
    return parsed


def local_asset(asset_root, parsed):
    return asset_root / PurePosixPath(parsed.path).name


def head_asset(url, expected_size, asset_root, context, cache):
    if url in cache:
        return
    parsed = validate_github_asset_url(url, context)
    if asset_root is not None:
        path = local_asset(asset_root, parsed)
        if not path.is_file():
            fail(f"asset HEAD failed for {context}: local mirror is missing {path.name}")
        actual_size = path.stat().st_size
    else:
        request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                status = response.status
                length = response.headers.get("Content-Length")
        except urllib.error.HTTPError as error:
            fail(f"asset HEAD failed for {context}: HTTP {error.code} for {url}")
        except (urllib.error.URLError, TimeoutError, OSError) as error:
            fail(f"asset HEAD failed for {context}: {error}")
        if status != 200:
            fail(f"asset HEAD failed for {context}: HTTP {status} for {url}")
        if length is None:
            fail(f"asset HEAD failed for {context}: missing Content-Length for {url}")
        try:
            actual_size = int(length)
        except ValueError:
            fail(f"asset HEAD failed for {context}: invalid Content-Length {length}")
    if actual_size != expected_size:
        fail(f"asset HEAD size mismatch for {context}: expected {expected_size}, got {actual_size} at {url}")
    cache[url] = True


def sha256_asset(url, expected_size, expected_sha256, asset_root, context):
    parsed = validate_github_asset_url(url, context)
    digest = hashlib.sha256()
    total = 0
    if asset_root is not None:
        path = local_asset(asset_root, parsed)
        if not path.is_file():
            fail(f"asset SHA-256 download failed for {context}: local mirror is missing {path.name}")
        stream_context = path.open("rb")
    else:
        request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        try:
            stream_context = urllib.request.urlopen(request, timeout=120)
        except (urllib.error.URLError, TimeoutError, OSError) as error:
            fail(f"asset SHA-256 download failed for {context}: {error}")
    with stream_context as stream:
        while True:
            chunk = stream.read(1024 * 1024)
            if not chunk:
                break
            total += len(chunk)
            digest.update(chunk)
    if total != expected_size:
        fail(f"asset SHA-256 download size mismatch for {context}: expected {expected_size}, got {total}")
    actual = digest.hexdigest()
    if actual != expected_sha256:
        fail(f"asset SHA-256 mismatch for {context}: expected {expected_sha256}, got {actual}")


def asset_entries(payload):
    release = payload.get("release", {})
    current_engine = int(release.get("engine", 0))
    current_runtime = int(release.get("runtime", 0))
    entries = []
    for engine in payload.get("engines", []):
        entries.append(("engine", int(engine.get("serial", 0)), engine.get("asset", {}), current_engine))
    for runtime in payload.get("runtimes", []):
        entries.append(("runtime", int(runtime.get("serial", 0)), runtime.get("asset", {}), current_runtime))
    return entries


def should_hash_asset(kind, serial, current_serial, size, sha256, now):
    if size <= SMALL_ASSET_HASH_LIMIT:
        return True, "small asset full download"
    if serial == current_serial:
        return True, f"current {kind} target full download"
    sample = (int(sha256[:8], 16) + now.timetuple().tm_yday) % ROLLBACK_ENGINE_SAMPLE_MODULUS == 0
    if sample:
        return True, f"deterministic rollback {kind} sample full download"
    return False, f"rollback {kind} outside today's deterministic hash sample"


def check_assets(payload, asset_root, now):
    checked_urls = {}
    hashed = []
    sampled_out = []
    for kind, serial, asset, current_serial in asset_entries(payload):
        context = f"{kind} serial {serial}"
        if not isinstance(asset, dict):
            fail(f"asset in {context} is not an object")
        urls = asset.get("urls")
        if not isinstance(urls, list) or not urls:
            fail(f"asset in {context} has no URLs")
        try:
            size = int(asset.get("size"))
            sha256 = str(asset.get("sha256"))
        except (TypeError, ValueError):
            fail(f"asset in {context} has invalid size or SHA-256")
        if size <= 0 or len(sha256) != 64:
            fail(f"asset in {context} has invalid size or SHA-256")
        for url in urls:
            head_asset(url, size, asset_root, context, checked_urls)
        full_hash, reason = should_hash_asset(kind, serial, current_serial, size, sha256, now)
        key = (sha256, tuple(urls))
        if full_hash and key not in hashed:
            errors = []
            for url in urls:
                try:
                    sha256_asset(url, size, sha256, asset_root, context)
                    errors = []
                    break
                except CheckFailure as error:
                    errors.append(str(error))
            if errors:
                fail(errors[-1])
            hashed.append(key)
        elif not full_hash:
            sampled_out.append((kind, serial))
    return {
        "head_checked_urls": len(checked_urls),
        "sha256_checked_assets": len(hashed),
        "rollback_assets_outside_hash_sample": len(sampled_out),
        "large_asset_hash_rule": "assets up to 32 MiB and the current engine or runtime target are always downloaded and hashed; rollback-only large engines are fully hashed on a deterministic one-in-four daily sample and otherwise receive HEAD size checks; the owner upload flow fully hashes every asset before publication, and later sampled hashes detect inconsistent immutable storage",
    }


def notes_file_for(docs, notes_url, release_id):
    parsed = urllib.parse.urlparse(notes_url if isinstance(notes_url, str) else "")
    if parsed.scheme != "https" or parsed.netloc != "arc.axu.dev":
        fail(f"release notes URL for {release_id} is not https://arc.axu.dev: {notes_url}")
    if not parsed.path.startswith("/release-notes/") or parsed.path in ("/release-notes", "/release-notes/"):
        fail(f"release notes URL for {release_id} does not name a release page: {notes_url}")
    path = urllib.parse.unquote(parsed.path)
    if path.endswith("/"):
        path += "index.html"
    pure = PurePosixPath(path.lstrip("/"))
    if any(part in ("", ".", "..") for part in pure.parts):
        fail(f"release notes URL for {release_id} has an unsafe path: {notes_url}")
    return docs.joinpath(*pure.parts)


def check_manifest_endpoints(payload, channel):
    urls = payload.get("manifest_urls")
    expected = [
        f"https://arc.axu.dev/update/v1/{channel}.json",
        f"https://raw.githubusercontent.com/AdamEXu/arc-alive/pages/update/v1/{channel}.json",
    ]
    if not isinstance(urls, list) or len(urls) < 2 or urls[:2] != expected:
        fail(f"manifest endpoint check failed for {channel}: first URLs must be the Cloudflare Pages URL followed by the raw pages-branch fallback")


def check_payload_sidecar(docs, channel, envelope_path, payload_data):
    sidecar = docs / "update" / "v1" / f"{channel}.payload.json"
    if not sidecar.is_file():
        fail(f"readable payload sidecar is missing: {sidecar}")
    if sidecar.read_bytes() != payload_data:
        fail(f"readable payload sidecar does not match the signed payload: {sidecar}")


def check_notes(docs, payload):
    release = payload.get("release")
    if not isinstance(release, dict):
        fail("signed payload has no release object")
    release_id = release.get("id")
    notes_html = release.get("notes_html")
    notes_url = release.get("notes_url")
    if not isinstance(release_id, str) or not release_id:
        fail("signed release has no id")
    if not isinstance(notes_html, str) or not notes_html:
        fail(f"signed release {release_id} has no notes_html")
    path = notes_file_for(docs, notes_url, release_id)
    if not path.is_file():
        fail(f"release notes page is missing for {release_id}: {path}")
    expected = ("<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" +
                f"<title>Arc Alive {release_id}</title>\n</head>\n<body>\n{notes_html}\n</body>\n</html>\n")
    if path.read_bytes() != expected.encode("utf-8"):
        fail(f"release notes page {path} does not match signed notes_html for {release_id}")
    return str(path)


def install_script_value(text, pattern, label):
    matches = re.findall(pattern, text, flags=re.MULTILINE)
    if len(matches) != 1:
        fail(f"install script check failed: expected exactly one {label} line")
    return matches[0]


def check_install_script(docs, previous_docs, asset_root, skip_assets):
    path = docs / "install"
    if not path.is_file():
        if previous_docs is not None and (previous_docs / "install").is_file():
            fail("published install script removed: install")
        return None
    data = path.read_bytes()
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        fail("install script check failed: not UTF-8")
    syntax = subprocess.run(["/bin/bash", "-n", str(path)], capture_output=True, text=True, check=False)
    if syntax.returncode != 0:
        fail(f"install script check failed: bash -n rejected it: {syntax.stderr.strip()}")
    url = install_script_value(text, r'^  local installer_url="([^"]*)"$', "installer_url")
    sha256 = install_script_value(text, r'^  local installer_sha256="([0-9a-f]{64})"$', "installer_sha256")
    size = int(install_script_value(text, r"^  local installer_size=([1-9][0-9]*)$", "installer_size"))
    parsed = validate_github_asset_url(url, "install script")
    match = INSTALLER_ASSET_PATH.match(parsed.path)
    if not match or parsed.query or parsed.fragment:
        fail(f"install script check failed: {url} is not Arc-Alive-Installer.zip of a pinned installer release")
    tag = match.group(1)
    generated = subprocess.run(
        [str(INSTALL_SCRIPT_GENERATOR), "--tag", tag, "--sha256", sha256, "--size", str(size), "--output", "-"],
        capture_output=True, check=False,
    )
    if generated.returncode != 0:
        fail(f"install script check failed: generator refused it: {generated.stderr.decode(errors='replace').strip()}")
    if generated.stdout != data:
        fail("install script check failed: docs/install does not match the output of scripts/make-install-script.sh")
    if not skip_assets:
        head_asset(url, size, asset_root, "install script", {})
        sha256_asset(url, size, sha256, asset_root, "install script")
    return {"tag": tag, "size": size, "sha256": sha256, "assets_checked": not skip_assets}


def compare_previous(channel, payload, delegation_version, previous_docs, current_envelope_path=None, current_docs=None):
    if previous_docs is None:
        return "not checked"
    previous_path = previous_docs / "update" / "v1" / f"{channel}.json"
    if not previous_path.is_file():
        return "new channel"
    if current_envelope_path is not None and current_envelope_path.read_bytes() == previous_path.read_bytes():
        sidecar_name = f"{channel}.payload.json"
        current_sidecar = current_docs / "update" / "v1" / sidecar_name if current_docs is not None else None
        previous_sidecar = previous_docs / "update" / "v1" / sidecar_name
        if current_sidecar is None or not previous_sidecar.is_file() or current_sidecar.read_bytes() != previous_sidecar.read_bytes():
            fail(f"unchanged channel {channel} does not match the published payload sidecar byte for byte")
        return "unchanged"
    _, _, previous, previous_delegation_version, _, _ = decode_envelope(previous_path)
    serial = int(payload.get("serial", 0))
    previous_serial = int(previous.get("serial", 0))
    if serial <= previous_serial:
        fail(f"serial monotonicity failed for {channel}: {serial} does not exceed published serial {previous_serial}")
    release = payload.get("release", {})
    previous_release = previous.get("release", {})
    build = int(release.get("build", 0))
    previous_build = int(previous_release.get("build", 0))
    if build < previous_build:
        fail(f"release build monotonicity failed for {channel}: {build} is below published build {previous_build}")
    for field, label in (("engine", "engine"), ("runtime", "runtime")):
        value = int(release.get(field, 0))
        previous_value = int(previous_release.get(field, 0))
        if value < previous_value:
            fail(f"target {label} serial rollback for {channel}: {value} is below published {previous_value}")
    if delegation_version < previous_delegation_version:
        fail(f"delegation version rollback for {channel}: {delegation_version} is below published {previous_delegation_version}")
    return "increased"


def scan_channels(previous_docs):
    update_dir = previous_docs / "update" / "v1" if previous_docs is not None else None
    if update_dir is None or not update_dir.is_dir():
        return set()
    return {path.name[:-5] for path in update_dir.glob("*.json") if not path.name.endswith(".payload.json")}


def verify_docs(args):
    docs = args.docs.resolve()
    if not docs.is_dir():
        fail(f"docs directory does not exist: {docs}")
    update_dir = docs / "update" / "v1"
    manifests = sorted(
        path for path in update_dir.glob("*.json")
        if path.is_file() and not path.name.endswith(".payload.json")
    ) if update_dir.is_dir() else []
    if not manifests:
        fail(f"no channel manifests found in {update_dir}")
    channels = {path.name[:-5] for path in manifests}
    for channel in channels:
        if channel not in ("stable", "beta"):
            fail(f"unknown channel manifest {channel}.json; only stable and beta are supported")
    previous_channels = scan_channels(args.previous_docs.resolve() if args.previous_docs else None)
    missing = sorted(previous_channels - channels)
    if missing:
        fail(f"published channel manifests removed: {', '.join(missing)}")

    now = args.now or datetime.now(timezone.utc)
    tool = args.release_tool.resolve()
    results = []
    all_payloads = []
    for envelope_path in manifests:
        channel = envelope_path.name[:-5]
        _, payload_data, payload, previous_delegation_version, delegation_issued, delegation_expires = decode_envelope(envelope_path)
        manifest_issued = parse_time(payload.get("issued"), f"{channel} issued")
        manifest_expires = parse_time(payload.get("expires"), f"{channel} expires")
        verify_time = now
        if args.expiry_scan and delegation_issued is not None:
            if manifest_expires <= now or (delegation_expires is not None and delegation_expires <= now):
                verify_time = max(manifest_issued, delegation_issued) + timedelta(seconds=1)
        verified = run_client_verifier(tool, envelope_path, channel, args.root_public_key, verify_time)
        verified_payload = verified.get("payload")
        if verified_payload != payload:
            fail(f"client verifier payload mismatch for {channel}")
        delegation = verified.get("delegation", {})
        delegation_version = int(delegation.get("version", previous_delegation_version))
        delegation_expiry = parse_time(delegation.get("expires"), f"{channel} delegation expiry")
        if not args.expiry_scan:
            if manifest_expires - now < timedelta(days=30):
                fail(f"manifest expiry check failed for {channel}: expires {format_time(manifest_expires)}, less than 30 days away")
            if delegation_expiry - now < timedelta(days=120):
                fail(f"delegation expiry check failed for {channel}: expires {format_time(delegation_expiry)}, less than 120 days away")
        check_manifest_endpoints(payload, channel)
        check_payload_sidecar(docs, channel, envelope_path, payload_data)
        notes_path = check_notes(docs, payload)
        monotonic = compare_previous(channel, payload, delegation_version, args.previous_docs.resolve() if args.previous_docs else None, envelope_path, docs)
        manifest_days = (manifest_expires - now).total_seconds() / 86400
        delegation_days = (delegation_expiry - now).total_seconds() / 86400
        results.append({
            "channel": channel,
            "serial": int(payload.get("serial", 0)),
            "release_id": payload.get("release", {}).get("id"),
            "monotonicity": monotonic,
            "notes_file": notes_path,
            "manifest_expires": format_time(manifest_expires),
            "manifest_days_remaining": round(manifest_days, 2),
            "manifest_expiry_reminder": manifest_days < 30,
            "delegation_expires": format_time(delegation_expiry),
            "delegation_days_remaining": round(delegation_days, 2),
            "delegation_expiry_reminder": delegation_days < 120,
        })
        all_payloads.append((channel, payload))

    if args.skip_assets:
        asset_summary = {"skipped": True, "large_asset_hash_rule": "not checked during expiry scan"}
    else:
        asset_summary = check_assets(payload, args.asset_root.resolve() if args.asset_root else None, now) if len(all_payloads) == 1 else None
    if not args.skip_assets and asset_summary is None:
        combined = {"head_checked_urls": 0, "sha256_checked_assets": 0, "rollback_assets_outside_hash_sample": 0}
        for channel, channel_payload in all_payloads:
            summary = check_assets(channel_payload, args.asset_root.resolve() if args.asset_root else None, now)
            combined["head_checked_urls"] += summary["head_checked_urls"]
            combined["sha256_checked_assets"] += summary["sha256_checked_assets"]
            combined["rollback_assets_outside_hash_sample"] += summary["rollback_assets_outside_hash_sample"]
        combined["large_asset_hash_rule"] = "assets up to 32 MiB and the current engine or runtime target are always downloaded and hashed; rollback-only large engines are fully hashed on a deterministic one-in-four daily sample and otherwise receive HEAD size checks; the owner upload flow fully hashes every asset before publication, and later sampled hashes detect inconsistent immutable storage"
        asset_summary = combined

    install_script = None
    if not args.expiry_scan:
        install_script = check_install_script(
            docs, args.previous_docs.resolve() if args.previous_docs else None,
            args.asset_root.resolve() if args.asset_root else None, args.skip_assets)

    output = {
        "ok": True,
        "channels": results,
        "assets": asset_summary,
        "install_script": install_script,
    }
    if args.expiry_scan:
        output["reminders"] = [
            item for item in results
            if item["manifest_expiry_reminder"] or item["delegation_expiry_reminder"]
        ]
    return output


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Verify signed update metadata before publishing docs to the pages branch. Large engine hashing uses target coverage plus a deterministic one-in-four daily sample for rollback-only entries."
    )
    parser.add_argument("--docs", type=Path, default=Path("docs"))
    parser.add_argument("--previous-docs", type=Path)
    parser.add_argument("--release-tool", type=Path, default=Path("scripts/release-tool.sh"))
    parser.add_argument("--root-public-key", action="append", default=[])
    parser.add_argument("--asset-root", type=Path)
    parser.add_argument("--expiry-scan", action="store_true")
    parser.add_argument("--skip-assets", action="store_true")
    parser.add_argument("--now")
    args = parser.parse_args(argv)
    if args.now:
        args.now = parse_time(args.now, "--now")
    try:
        output = verify_docs(args)
    except CheckFailure as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    print(json.dumps(output, sort_keys=True, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
