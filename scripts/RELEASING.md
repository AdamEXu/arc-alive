# Arc Alive release runbook

This runbook covers the owner-side release flow. It does not push anything. The publish step prints the GitHub Release assets and the files that a later CI job or manual pages-branch commit must contain.

All commands are run from the repository root. The wrappers in `scripts/` build the release configuration of `updater/Sources/arc-alive-release` and pass their arguments through.

Important rules:

- Never write private keys inside this repository.
- Keep both root keys offline except while signing a delegation.
- Keep the release key on the owner Mac only.
- Do not reuse or decrease manifest serials.
- Do not package a helper built with test-only controls. The runtime packager runs `updater/scripts/check-release-binary.sh` and also checks that the two production root anchors are present.
- The tool verifies every signed envelope with the same `ArcAliveUpdateCore` verifier used by clients before writing it.

## 1. One-time key ceremony

Choose a private folder outside the repository. The example uses an encrypted offline volume:

```sh
scripts/key-ceremony.sh generate --output /Volumes/arc-update-owner-keys
```

This writes:

- `root-1.ed25519.json`
- `root-2.ed25519.json`
- `release.ed25519.json`

Private key files are mode 600. The command prints the root public keys and a Swift source snippet for `TrustAnchors.production`. Put only the two root public keys into the helper source. Do not copy private key material into source control or documentation.

Copy `release.ed25519.json` to the owner Mac key folder, for example:

```sh
mkdir -p "$HOME/.arc-alive-release"
cp /Volumes/arc-update-owner-keys/release.ed25519.json "$HOME/.arc-alive-release/release.ed25519.json"
chmod 600 "$HOME/.arc-alive-release/release.ed25519.json"
```

Remove the release private key from the offline root-key volume after verifying the copy. Keep both root key files offline.

## 2. Create or renew the release-key delegation

A delegation is normally valid for 18 months. It must be signed by one offline root key:

```sh
scripts/key-ceremony.sh delegation \
  --root-key /Volumes/arc-update-owner-keys/root-1.ed25519.json \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --lifetime-months 18 \
  --output "$HOME/.arc-alive-release/delegation.json"
```

For renewal, bump the version from the previous signed delegation:

```sh
scripts/key-ceremony.sh delegation \
  --root-key /Volumes/arc-update-owner-keys/root-1.ed25519.json \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --bump-from "$HOME/.arc-alive-release/delegation-old.json" \
  --lifetime-months 18 \
  --output "$HOME/.arc-alive-release/delegation.json"
```

To revoke an old release key, pass its eight-character lowercase key ID and delegate the replacement key:

```sh
scripts/key-ceremony.sh delegation \
  --root-key /Volumes/arc-update-owner-keys/root-1.ed25519.json \
  --release-key "$HOME/.arc-alive-release/release-new.ed25519.json" \
  --bump-from "$HOME/.arc-alive-release/delegation-old.json" \
  --revoke OLDKEYID \
  --output "$HOME/.arc-alive-release/delegation.json"
```

Renew before expiry. Do not wait for clients to start rejecting expired delegations.

## 3. Package an engine asset

The input must be the final signed `ArcCore.framework`. The packager creates a deterministic zip whose only top-level entry is `ArcCore.framework`, computes the framework tree hash from the framework root, computes zip size and SHA-256, and writes manifest metadata.

```sh
scripts/make-engine-asset.sh \
  --framework /path/to/ArcCore.framework \
  --output-dir /path/to/release-work \
  --serial 2026112601 \
  --name 159.0.8154.34-r2 \
  --chromium 159.0.8154.34 \
  --arch arm64 \
  --min-macos 12.0 \
  --runtime-min 12 \
  --shell-format 2 \
  --arc-build 89123 --arc-build 89666 --arc-build 90280 \
  --arc-build 90370 --arc-build 90755 --arc-build 90936 \
  --arc-build 91305 --arc-build 91404 --arc-build 91442 --arc-build 91540 \
  --cert-sha1 0123456789abcdef0123456789abcdef01234567 \
  --check-engine-script /path/to/check-engine.sh \
  --arc-binary /path/to/signed/Arc
```

Outputs:

- `ArcCore-<name>-<architectures>.zip` unless `--asset-name` overrides it
- `engine.json`

`--same-profile-as` may be repeated when a previous engine uses the same profile layout. Architecture values are `arm64` and `x86_64`. Comma-separated lists also work for `--arch`, `--shell-format`, `--arc-build`, and `--same-profile-as`.

## 4. Package a runtime asset

Build the final runtime payload first. The payload root must contain the runtime files exactly as they should appear below `Runtimes/<serial>/`, including:

- `ArcKeepAlive.dylib`
- `bin/arc-alive-update`
- helper tools and scripts
- default config files
- any other runtime support files

The packager inserts `runtime.json` into the payload before hashing, so use the metadata output path for the manifest input:

```sh
scripts/make-runtime.sh \
  --payload /path/to/runtime-payload \
  --output-dir /path/to/release-work \
  --serial 14 \
  --version 1.4.0 \
  --shell-format 2 \
  --cert-sha1 0123456789abcdef0123456789abcdef01234567 \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64
```

Outputs:

- `ArcAliveRuntime-<version>-<serial>.zip` unless `--asset-name` overrides it
- `runtime.json`

The command refuses a helper containing `--allow-insecure-localhost`, `--test-skip-`, `--test-root-keys`, `--check-engine-script`, `--arc-binary`, or `ARC_ALIVE_UPDATE_TEST_FAST`. It also refuses a helper that does not contain both supplied production root public keys.

## 5. Release description file

Create a small JSON file such as `release-description.json`:

```json
{
  "channel": "stable",
  "release": {
    "id": "2026.48.1",
    "build": 202604801,
    "title": "Arc Alive 2026.48.1",
    "notes_html_file": "notes/2026.48.1.html",
    "notes_url": "https://arc.axu.dev/release-notes/2026.48.1.html",
    "engine": 2026112601,
    "runtime": 14,
    "rollout_percent": 10,
    "critical": false
  },
  "engine_assets": [
    {
      "metadata": "engine.json",
      "urls": [
        "https://github.com/AdamEXu/arc-keepalive/releases/download/engine-2026112601/ArcCore-159.0.8154.34-r2-arm64.zip"
      ]
    }
  ],
  "runtime_assets": [
    {
      "metadata": "runtime.json",
      "urls": [
        "https://github.com/AdamEXu/arc-keepalive/releases/download/runtime-14/ArcAliveRuntime-1.4.0-14.zip"
      ]
    }
  ],
  "holds": [],
  "rollback": null
}
```

`notes_html_file` may point at either a Markdown source file or an HTML fragment in the allowed subset. Relative paths are resolved relative to the description file. `rollback` is normally null. When used it has the form:

```json
{"from": 2026112602, "to": 2026112601}
```

Both serials must have engine entries in the manifest. Rollback is an emergency engine rollback control.

## 6. Author and sign a channel manifest

Preview first:

```sh
scripts/manifest.sh update \
  --description release-description.json \
  --delegation "$HOME/.arc-alive-release/delegation.json" \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64 \
  --output update/v1/stable.json \
  --dry-run
```

Then write it:

```sh
scripts/manifest.sh update \
  --description release-description.json \
  --delegation "$HOME/.arc-alive-release/delegation.json" \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64 \
  --output update/v1/stable.json
```

When updating an existing channel, pass the currently published signed envelope:

```sh
  --existing update/v1/stable.json
```

The tool chooses a date-based serial greater than the existing serial. `--serial N` is available for controlled migrations, but a serial that reuses or decreases the current serial is refused. Target engine and runtime serials must not decrease. The output sidecar is `<channel>.payload.json`, the exact readable payload bytes embedded in the signed envelope.

The lower-level commands are available when needed:

- `scripts/manifest.sh propose --description FILE --output payload.json`
- `scripts/manifest.sh sign --payload payload.json ... --output update/v1/stable.json`
- `scripts/manifest.sh promote ...`
- `scripts/manifest.sh hold ...`

## 7. Hold or reduce a bad release

To stop new rollout while preserving the release metadata, create a new manifest serial with a lower rollout and optional artifact hold:

```sh
scripts/manifest.sh hold \
  --existing update/v1/stable.json \
  --delegation "$HOME/.arc-alive-release/delegation.json" \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64 \
  --rollout-percent 0 \
  --hold 2026112601 \
  --output update/v1/stable-next.json
```

Review the output, then replace `update/v1/stable.json` in the pages publish input. A hold applies to the engine or runtime artifact serial, not the manifest serial. For an emergency engine rollback, author a new description with `rollback` and both engine entries present, then sign it as a normal update. Rollback ignores rollout percentage when applicable.

To increase rollout after validation, use `promote`:

```sh
scripts/manifest.sh promote \
  --existing update/v1/stable.json \
  --delegation "$HOME/.arc-alive-release/delegation.json" \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64 \
  --rollout-percent 100 \
  --output update/v1/stable-next.json
```

## 8. Release notes

Render a notes Markdown file as validated HTML. HTML input is also accepted if it already uses the allowed subset:

```sh
scripts/release-notes.sh \
  --input notes/2026.48.1.md \
  --release-id 2026.48.1 \
  --output release-notes/2026.48.1.html
```

Allowed HTML is intentionally small: headings, paragraphs, lists, links, emphasis, strong text and code. Links must use HTTPS.

## 9. Publish plan

After uploading or while preparing to upload the zips, print the full plan:

```sh
scripts/publish-plan.sh \
  --envelope update/v1/stable.json \
  --payload update/v1/stable.payload.json \
  --notes-html notes/2026.48.1.html \
  --asset ArcCore-159.0.8154.34-r2-arm64.zip \
  --asset ArcAliveRuntime-1.4.0-14.zip \
  --dry-run
```

To stage the exact pages-branch files locally without pushing:

```sh
scripts/publish-plan.sh \
  --envelope update/v1/stable.json \
  --payload update/v1/stable.payload.json \
  --notes-html notes/2026.48.1.html \
  --asset ArcCore-159.0.8154.34-r2-arm64.zip \
  --asset ArcAliveRuntime-1.4.0-14.zip \
  --output-dir /path/to/pages-checkout
```

The pages files are:

- `update/v1/<channel>.json`: signed canonical envelope
- `update/v1/<channel>.payload.json`: readable exact payload bytes
- `release-notes/<id>.html`: validated release notes

The JSON output also lists the GitHub Release asset names. The tool never pushes, creates a GitHub Release, or commits to the pages branch.

## 10. Weekly stable release checklist

1. Build and sign the engine and runtime artifacts outside the repository.
2. Package the engine and runtime assets.
3. Write release notes and the release description file.
4. Dry-run `manifest update` with the existing channel envelope.
5. Sign the update and inspect the output JSON.
6. Dry-run the publish plan.
7. Upload only the listed zips to the GitHub Release.
8. Commit only the listed files to the pages branch through the normal CI or manual flow.
9. Start at a low rollout percentage, then use `manifest promote` to increase it.
10. If problems appear, use `manifest hold` with rollout 0, or author an emergency rollback.
