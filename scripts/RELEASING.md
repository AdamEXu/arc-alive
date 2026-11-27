# Arc Alive release runbook

This runbook covers the owner-side release flow. The tools never push, never create a GitHub Release and never commit. Every signed file goes to `docs/` on `main`; CI verifies it and fast-forwards `pages`, which Cloudflare Pages deploys.

All commands are run from the repository root, and relative paths are resolved from there. The wrappers in `scripts/` build the release configuration of `updater/Sources/arc-alive-release` (build output goes to stderr) and pass their arguments through; stdout is one JSON object. `ROOT1_BASE64` and `ROOT2_BASE64` below are the two root public keys printed by the key ceremony. Once they are compiled into `TrustAnchors.production`, the `--root-public-key` options may be left out; if given they must match the compiled-in anchors.

Rules that protect every installed client:

- Never write private keys inside any git repository. The tool refuses, and it never overwrites an existing key file.
- Keep both root keys offline except while signing a delegation. Keep at least two independent backups of each root key (section 1).
- Always pass `--existing` with the currently published envelope of the same channel. `--initial` is only for the very first manifest of a channel.
- Always run with `--dry-run` first and read the JSON output, including `warnings`.
- Upload the release assets before pushing the manifest that points at them.
- Never commit to `pages` directly. Commit to `docs/` on `main` and let CI verify and publish.
- Re-sign each channel at least every 60 days even without a release (section 8), and renew the delegation when fewer than 120 days remain (section 2).
- Do not package a helper built with test-only controls. The runtime packager runs `updater/scripts/check-release-binary.sh`, refuses a helper that contains the test-only root anchors, and checks that both production root anchors are present.
- The tool verifies every signed envelope with the same `ArcAliveUpdateCore` verifier used by clients before writing it, and round-trips every zip through the helper's own extraction and verification code.

## 1. One-time key ceremony

Choose an empty private folder outside every repository, ideally on an encrypted offline volume:

```sh
scripts/key-ceremony.sh generate --output /Volumes/arc-update-owner-keys/ceremony-1
```

This writes `root-1.ed25519.json`, `root-2.ed25519.json` and `release.ed25519.json` with mode 600 into a mode 700 folder, and prints the public keys and a Swift snippet for `TrustAnchors.production`. Put only the two root public keys into the helper source and `SECURITY.md`.

Back up before anything else. Losing both copies of the root keys means the delegation can never be renewed: updates stop for every client when it expires, and only a new installer can recover them.

1. Store each root key file in two independent places, for example the password manager and a second encrypted drive kept elsewhere, or a paper copy of the `ed25519_private` value.
2. Restore one backup into a scratch folder and sign a throwaway delegation with it (`--version 1 --output /tmp/...`), then delete the scratch files. This proves the backup works.
3. Store `release.ed25519.json` in the password manager too. Losing only the release key is recoverable: delegate a new one with a root key (section 2).

Copy the release key to the owner Mac key folder and remove it from the offline volume after verifying the copy:

```sh
mkdir -m 700 -p "$HOME/.arc-alive-release"
cp /Volumes/arc-update-owner-keys/ceremony-1/release.ed25519.json "$HOME/.arc-alive-release/"
chmod 600 "$HOME/.arc-alive-release/release.ed25519.json"
```

The tool refuses key files that other users can read.

## 2. Create, renew or revoke the release-key delegation

The first delegation of the project uses `--version 1`:

```sh
scripts/key-ceremony.sh delegation \
  --root-key /Volumes/arc-update-owner-keys/ceremony-1/root-1.ed25519.json \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --version 1 \
  --lifetime-months 18 \
  --output "$HOME/.arc-alive-release/delegation.json"
```

Every later delegation bumps from the published one, so the version can never go backwards. Pass the published stable envelope; the tool reads the delegation inside it and carries earlier revocations forward:

```sh
scripts/key-ceremony.sh delegation \
  --root-key /Volumes/arc-update-owner-keys/ceremony-1/root-1.ed25519.json \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --bump-from docs/update/v1/stable.json \
  --lifetime-months 18 \
  --output "$HOME/.arc-alive-release/delegation.json"
```

Renewal plan: a delegation lasts 18 months. Renew when fewer than 120 days remain; the manifest commands print a warning from that point, CI fails from that point, and clients show the stale-updates notice when 30 days remain. Put a calendar reminder for 14 months after each signing.

To revoke a release key (for example after a leak), delegate the replacement and name the old key ID:

```sh
scripts/key-ceremony.sh delegation \
  --root-key /Volumes/arc-update-owner-keys/ceremony-1/root-1.ed25519.json \
  --release-key "$HOME/.arc-alive-release/release-new.ed25519.json" \
  --bump-from docs/update/v1/stable.json \
  --revoke OLDKEYID \
  --output "$HOME/.arc-alive-release/delegation.json"
```

A new delegation reaches clients only inside a signed manifest. Immediately after renewing or revoking, re-sign every channel with the new delegation and the matching release key (section 8), then commit and push. Until then clients keep using the old delegation.

## 3. Package an engine asset

The input must be the final signed `ArcCore.framework`. The packager verifies the certificate leaf and signature, runs `check-engine.sh` against each given Arc binary, creates a deterministic zip whose only top-level entry is `ArcCore.framework`, extracts it again with the helper's own code, and checks the tree hash, unpacked size, symlinks and signature of the extracted copy before writing `engine.json`.

```sh
scripts/make-engine-asset.sh \
  --framework /path/to/ArcCore.framework \
  --output-dir /path/to/release-work/engine-2026112601 \
  --serial 2026112601 \
  --name 159.0.8154.34-r2 \
  --chromium 159.0.8154.34 \
  --arch arm64 \
  --min-macos 12.0 \
  --runtime-min 12 \
  --shell-format 2 \
  --cert-sha1 0123456789abcdef0123456789abcdef01234567 \
  --check-engine-script check-engine.sh \
  --arc-binary /path/to/archived/Arc-89123 \
  --arc-binary /path/to/archived/Arc-91540
```

Pass every archived known Arc binary with `--arc-binary`. `--arc-build` defaults to the known build list; pass it only to change that list. `--same-profile-as` may be repeated when a previous engine uses the same profile layout. Comma-separated lists also work for `--arch`, `--shell-format`, `--arc-build` and `--same-profile-as`.

Use one output folder per engine serial and keep it: a later rollback description needs that engine's `engine.json`.

Outputs: `ArcCore-<name>-<architectures>.zip` (unless `--asset-name` overrides it) and `engine.json`.

## 4. Package a runtime asset

Build the final runtime payload first, with a helper built in release configuration from source that contains the production anchors. The payload root holds the files exactly as they appear below `Runtimes/<serial>/`: `ArcKeepAlive.dylib`, `bin/arc-alive-update`, the helper tools and scripts, and the default config files. The packager inserts `runtime.json` before hashing.

```sh
scripts/make-runtime.sh \
  --payload /path/to/runtime-payload \
  --output-dir /path/to/release-work/runtime-14 \
  --serial 14 \
  --version 1.4.0 \
  --shell-format 2 \
  --cert-sha1 0123456789abcdef0123456789abcdef01234567 \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64
```

Outputs: `ArcAliveRuntime-<version>-<serial>.zip` (unless `--asset-name` overrides it) and `runtime.json`.

## 5. Upload the assets

Create the GitHub Releases (`engine-<serial>`, `runtime-<serial>`), upload the zips under exactly the file names the packager printed, and make the releases immutable. Download each asset from its public URL and compare its SHA-256 with the packager output. Clients see nothing yet: no manifest points at the assets.

CI repeats the publication checks after the manifest is committed. It sends a HEAD request to every signed GitHub Release asset URL and compares `Content-Length` with the signed size. Assets up to 32 MiB and the current engine or runtime target are downloaded and fully hashed. Rollback-only large assets are fully hashed on a deterministic one-in-four daily sample; on other days they receive the HEAD size check; the owner upload flow fully hashes every asset before publication, and later sampled hashes detect inconsistent immutable storage.

## 6. Release description file

Write release notes as `notes/<release id>.md` (headings, paragraphs, lists, emphasis, code spans and `https` links only), then a description such as `release-work/2026.48.1/stable.json`:

```json
{
  "channel": "stable",
  "release": {
    "id": "2026.48.1",
    "sequence": 3,
    "title": "Arc Alive 2026.48.1",
    "notes_html_file": "../../notes/2026.48.1.md",
    "notes_url": "https://arc.axu.dev/release-notes/2026.48.1.html",
    "engine": 2026112601,
    "runtime": 14,
    "rollout_percent": 10,
    "critical": false
  },
  "engine_assets": [
    {
      "metadata": "../engine-2026112601/engine.json",
      "urls": [
        "https://github.com/AdamEXu/arc-alive/releases/download/engine-2026112601/ArcCore-159.0.8154.34-r2-arm64.zip"
      ]
    }
  ],
  "runtime_assets": [
    {
      "metadata": "../runtime-14/runtime.json",
      "urls": [
        "https://github.com/AdamEXu/arc-alive/releases/download/runtime-14/ArcAliveRuntime-1.4.0-14.zip"
      ]
    }
  ],
  "holds": [],
  "rollback": null
}
```

Relative paths are resolved from the description file. `sequence` counts releases (1 for the first, then one more for every new release id) and stays the same when a release is promoted from beta to stable. The tool writes `release.build` = 100000 + `sequence`, which Arc's update window shows next to the release id, for example "v2026.48.1 (100003)", and which stays above Arc's own build number 91540. It must grow with every release on the channel. `rollout_percent` is required. The tool keeps the previous engine and runtime entries from `--existing` so a rollback target stays described.

## 7. Author and sign a channel manifest

Preview, read the output, then write:

```sh
scripts/manifest.sh update \
  --description release-work/2026.48.1/stable.json \
  --existing docs/update/v1/stable.json \
  --delegation "$HOME/.arc-alive-release/delegation.json" \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64 \
  --output docs/update/v1/stable.json \
  --dry-run
```

Run the same command without `--dry-run` to write `docs/update/v1/stable.json` and its readable sidecar `stable.payload.json`. Only the first manifest of a channel uses `--initial` in place of `--existing`.

The tool chooses a date-based serial greater than the existing serial and refuses a serial, build, engine or runtime target that would go backwards, an `--existing` file from another channel, and a manifest that expires within 30 days. `--serial N` is available for controlled migrations only.

Beta first, then stable: author the beta manifest with a beta description and `--existing docs/update/v1/beta.json`. To publish the same release on stable, copy the description, set `"channel": "stable"`, and run `manifest update` with `--existing docs/update/v1/stable.json`. `promote` and `hold` never change the channel.

## 8. Promote, hold, roll back, re-sign

All of these take the published envelope of the channel as `--existing`, write a new serial, and keep the release itself. Write to a new file, review it, then move it over the published one.

Raise the rollout after validation. `promote` sets 100 when `--rollout-percent` is left out:

```sh
scripts/manifest.sh promote \
  --existing docs/update/v1/stable.json \
  --delegation "$HOME/.arc-alive-release/delegation.json" \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64 \
  --rollout-percent 50 \
  --output release-work/stable-next.json
```

Stop a bad release: `hold` with `--rollout-percent 0` and `--hold <engine or runtime serial>` (artifact serials, not the manifest serial). A held serial is never downloaded or activated and a staged copy is discarded.

Emergency engine rollback: author a new description with `"rollback": {"from": <bad engine>, "to": <previous engine>}`, list both engines in `engine_assets` (the previous engine's kept `engine.json`), and sign it with `manifest update`. Clients follow it only when `from` lists `to` in `same_profile_as`; `from` is then treated as held.

Re-sign without a release, at least every 60 days and right after a delegation renewal: run `hold` with only the required options. It keeps the rollout and holds, takes a fresh serial, and embeds the delegation you pass:

```sh
scripts/manifest.sh hold \
  --existing docs/update/v1/stable.json \
  --delegation "$HOME/.arc-alive-release/delegation.json" \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64 \
  --output release-work/stable-resigned.json
```

Do this for every channel (`stable` and `beta`).

## 9. Publish plan and commit

The plan verifies the envelope with the client verifier, checks that the notes are exactly the signed `release.notes_html`, and checks every given zip against the signed size, SHA-256 and download file name. It lists any target asset you did not pass under `target_assets_not_given_must_already_exist`; those must already be uploaded.

```sh
scripts/publish-plan.sh \
  --envelope docs/update/v1/stable.json \
  --payload docs/update/v1/stable.payload.json \
  --notes-html notes/2026.48.1.md \
  --asset release-work/engine-2026112601/ArcCore-159.0.8154.34-r2-arm64.zip \
  --asset release-work/runtime-14/ArcAliveRuntime-1.4.0-14.zip \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64 \
  --dry-run
```

Without `--dry-run` and with `--output-dir .` it stages, relative to the repository root:

- `docs/update/v1/<channel>.json`: signed canonical envelope
- `docs/update/v1/<channel>.payload.json`: readable exact payload bytes
- `docs/release-notes/<id>.html`: validated release notes

Commit those files on `main` and push. Do not commit to `pages` directly. The publication workflow verifies every envelope with the client verifier using the compiled-in production anchors, compares serials and target versions with the current `pages` tip, checks the notes byte for byte, checks the GitHub Release assets, and then creates a new `pages` commit whose root tree is exactly `docs/`. The push is not forced: if another publication wins the race, the workflow fails instead of overwriting it.

Until the production anchors are compiled into the helper, this workflow intentionally fails closed with the production-anchor error. CI never has signing keys and never needs repository secrets beyond `GITHUB_TOKEN`.

After the deploy, fetch `https://arc.axu.dev/update/v1/<channel>.json` and compare it byte for byte with the committed file. Also check the raw fallback, `https://raw.githubusercontent.com/AdamEXu/arc-alive/pages/update/v1/<channel>.json`.

For a local end-to-end exercise of the same publication checks, run:

```sh
python3 tests/test-ci-verify.py
```

The dry-run creates fresh random test keys outside the repository, signs a temporary `docs/` tree with the release tool, verifies a passing case, and checks that signature, monotonicity, notes, payload-sidecar, asset, expiry and missing-production-anchor failures are each rejected.

## 10. Build and publish the installer zip

Rebuild the installer whenever stable gets a new runtime, and at least once per manifest re-signing period so new users start from a fresh seed. After the stable manifest is live:

```sh
SEED_MANIFEST=docs/update/v1/stable.json \
RUNTIME_ZIP=release-work/runtime-14/ArcAliveRuntime-1.4.0-14.zip \
scripts/make-installer.sh
```

The script refuses a runtime zip that is not exactly the seed manifest's target runtime (size and SHA-256) and a helper or dylib that contains test-only controls. Upload `dist/Arc Alive Installer.zip` to a new immutable GitHub Release and mark it latest. Put the SHA-256 the script prints into that release's notes. Download it again from its public URL, compare the SHA-256, unzip it and run the installer once on a test account before announcing it.

The installer is not code signed or notarized: anyone who can change the GitHub release can change what new users run. Keep hardware-key two-factor authentication on the GitHub account.

## 11. Weekly release checklist

1. Build and sign the engine and runtime outside the repository.
2. Package the engine and runtime (sections 3 and 4).
3. Upload the zips and check their public SHA-256 (section 5).
4. Write the notes and the beta description (section 6).
5. Dry-run, then sign the beta manifest with `--existing docs/update/v1/beta.json` (section 7). Read `warnings`.
6. Publish plan, commit on `main`, push, confirm the live Cloudflare and raw fallback files (section 9).
7. Let the owner Mac and the VM update from beta.
8. Repeat steps 4 to 6 for stable at a low rollout, then `promote` (section 8).
9. If problems appear: `hold` with rollout 0, or an emergency rollback.
10. When stable has a new runtime, rebuild and publish the installer zip (section 10).
