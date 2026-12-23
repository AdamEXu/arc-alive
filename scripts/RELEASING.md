# Arc Alive release runbook

This runbook covers the owner-side release flow. The tools never push, never create a GitHub Release and never commit. Every signed file goes to `docs/` on `main`; CI verifies it and fast-forwards `pages`, which Cloudflare Pages deploys.

All commands are run from the repository root, and relative paths are resolved from there. The wrappers in `scripts/` build the release configuration of `updater/Sources/arc-alive-release` (build output goes to stderr) and pass their arguments through; stdout is one JSON object. `ROOT1_BASE64` and `ROOT2_BASE64` below are the two root public keys printed by the key ceremony. Once they are compiled into `TrustAnchors.production`, the `--root-public-key` options may be left out; if given they must match the compiled-in anchors.

Rules that protect every installed client:

- Run `scripts/test-full.sh` and require it to pass before starting the release flow. Use `scripts/test-quick.sh` while iterating on small changes.
- Never write private keys inside any git repository. The tool refuses, and it never overwrites an existing key file.
- Keep both root keys offline except while signing a delegation. Keep at least two independent backups of each root key (section 1).
- Always pass `--existing` with the currently published envelope of the same channel. `--initial` is only for the very first manifest of a channel.
- Always run with `--dry-run` first and read the JSON output, including `warnings`.
- Upload the release assets before pushing the manifest that points at them.
- Never commit to `pages` directly. Commit to `docs/` on `main` and let CI verify and publish.
- Re-sign each channel at least every 30 days even without a release (section 8), and renew the delegation when fewer than 120 days remain (section 2).
- Do not package a helper built with test-only controls. The runtime packager runs `updater/scripts/check-release-binary.sh`, refuses a helper that contains the test-only root anchors, and checks that both production root anchors are present.
- The tool verifies every signed envelope with the same `ArcAliveUpdateCore` verifier used by clients before writing it, and round-trips every zip through the helper's own extraction and verification code.

## 1. One-time key ceremony

Choose an empty private folder outside every repository, ideally on an encrypted offline volume:

```sh
scripts/key-ceremony.sh generate --output /Volumes/arc-update-owner-keys/ceremony-1
```

This writes `root-1.ed25519.json`, `root-2.ed25519.json` and `release.ed25519.json` with mode 600 into a mode 700 folder, and prints the public keys and a Swift snippet for `TrustAnchors.production`. Put only the two root public keys into the helper source. Before publishing the first signed release, fill in the two fingerprint placeholders in `SECURITY.md`. Each fingerprint is the SHA-256 of the raw 32-byte public key, calculated without exposing the private key in the output:

```sh
python3 -c 'import base64, hashlib, json, sys; print(hashlib.sha256(base64.b64decode(json.load(open(sys.argv[1]))["ed25519_public"])).hexdigest())' /path/to/root-1.ed25519.json
python3 -c 'import base64, hashlib, json, sys; print(hashlib.sha256(base64.b64decode(json.load(open(sys.argv[1]))["ed25519_public"])).hexdigest())' /path/to/root-2.ed25519.json
```

Back up before anything else. Losing both copies of the root keys means the delegation can never be renewed: updates stop for every client when it expires, and only a new installer can recover them.

1. Store each root key file in two independent places, for example the password manager and a second encrypted drive kept elsewhere, or a paper copy of the `ed25519_private` value.
2. Restore one backup into a scratch folder and sign a throwaway delegation with it, then delete the scratch files. The check must name the release key and must be repeated once with each root key:

```sh
scripts/key-ceremony.sh delegation \
  --root-key /path/to/restored/root-1.ed25519.json \
  --release-key "$HOME/.arc-alive-release/release.ed25519.json" \
  --version 1 \
  --output /tmp/arc-alive-backup-check.json
rm -f /tmp/arc-alive-backup-check.json
```

Run the same command with `root-2.ed25519.json`. This proves the backup works.
3. Store `release.ed25519.json` in the password manager too. Losing only the release key is recoverable: delegate a new one with a root key (section 2).

Copy the release key to the owner Mac key folder and remove it from the offline volume after verifying the copy:

```sh
mkdir -m 700 -p "$HOME/.arc-alive-release"
cp /Volumes/arc-update-owner-keys/ceremony-1/release.ed25519.json "$HOME/.arc-alive-release/"
chmod 600 "$HOME/.arc-alive-release/release.ed25519.json"
```

The tool refuses key files that other users can read.

## Release signing certificate

Create a separate self-signed code-signing certificate named `Arc Alive Release Signing` in the owner Mac's login keychain. One repeatable way is `signing-identity.sh --create` with `KEEPALIVE_SIGNING_NAME="Arc Alive Release Signing"`; it creates the certificate if needed, grants codesign access to the key and prints the certificate SHA-1. Record that SHA-1 in the release log, not in git.

This certificate signs the engine framework and every loose Mach-O in the runtime payload. It is not the ed25519 manifest key and it is not the per-user `Arc Alive Local Signing` certificate used by installed copies. Back up the certificate and private key as a password-protected PKCS#12 in two independent places. Test the backup by importing it into a scratch keychain and signing `/usr/bin/true` copied into a temporary folder.

Sign release Mach-O files with `codesign --force --sign "$CERT_SHA1_OR_NAME" --timestamp=none`. Do not use hardened runtime, notarization options or a timestamp requirement: the design accepts the self-signed leaf by SHA-1, and these Apple-distribution options are not meaningful for that certificate. For an engine packaged by arc-alive's `scripts/package.sh`, let package.sh produce the framework first, then the owner re-signs the packaged `ArcCore.framework` and its Mach-O contents with the release certificate using the recipe above before running `make-engine-asset.sh`. The engine packager verifies the leaf SHA-1 both before and after zip round-trip extraction.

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

The input must be the final signed `ArcCore.framework`. It must carry `LICENSE`, `NOTICE`, `LICENSE.chromium` and `about_credits.html` in `Versions/A/Resources/licenses/`; arc-alive-engine's `scripts/package.sh` puts them there. The packager verifies the certificate leaf and signature, runs `check-engine.sh` against each given Arc binary, creates a deterministic zip whose only top-level entry is `ArcCore.framework`, extracts it again with the helper's own code, and checks the license files, tree hash, unpacked size, symlinks and signature of the extracted copy before writing `engine.json`.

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

Fetch and verify every archived known Arc binary first. A readable copy of the original `releases.arc.net` zips is at `/Volumes/T9/arc-archive/releases`; the owner's offline backup is `/Volumes/arc-update-owner-keys/arc-release-archive`. The archive zip for a release is `Arc-<version>-<build>.zip`, or `Arc-<version>.zip` for archives made before the build suffix was added. Run:

```sh
scripts/fetch-arc-binaries.sh \
  --archive-dir /path/to/arc-release-archive \
  --output-dir /path/to/archived
```

The script extracts `Arc.app/Contents/MacOS/Arc` as `Arc-<build>` for each build in `known-releases.txt` and refuses any missing file or SHA-256 mismatch. Pass every verified binary with `--arc-binary`. `--arc-build` defaults to the known build list; pass it only to change that list. `--same-profile-as` may be repeated when a previous engine uses the same profile layout. Comma-separated lists also work for `--arch`, `--shell-format`, `--arc-build` and `--same-profile-as`.

Use one output folder per engine serial and keep it: a later rollback description needs that engine's `engine.json`.

Outputs: `ArcCore-<name>-<architectures>.zip` (unless `--asset-name` overrides it) and `engine.json`.

## 4. Package a runtime asset

Build, sign and package the final runtime payload with one command. The payload root must contain exactly these required files before packaging: `apply.sh`, `check-engine.sh`, `signing-identity.sh`, `config.default.json`, `known-releases.txt`, `pinned-release.txt`, `store-root.txt`, `ArcKeepAlive.dylib`, `bin/arc-alive-update`, `bin/inject`, `bin/macho-scan`, `bin/keychain-grant`, `bin/app-swap`, `bin/arc-alive-import` and `licenses/SQLCipher-LICENSE.md`. `make-runtime.sh` refuses an incomplete payload and inserts `runtime.json` before hashing.

```sh
scripts/make-runtime-payload.sh \
  --output-dir /path/to/release-work/runtime-14 \
  --serial 14 \
  --version 1.4.0 \
  --cert-sha1 0123456789abcdef0123456789abcdef01234567 \
  --root-public-key ROOT1_BASE64 \
  --root-public-key ROOT2_BASE64
```

The script builds the release dylib, helper and tools and the Dia importer (`make importer`, which fetches and builds the pinned SQLCipher source, so it needs the network the first time), assembles `payload/`, signs every Mach-O with `--timestamp=none`, then invokes `make-runtime.sh`. It signs with the certificate whose SHA-1 is given as `--cert-sha1`, so the payload and the runtime metadata always name the same certificate; `--signing-identity` overrides that only for a nonstandard keychain setup. `make-runtime.sh` below is the lower-level step it runs, for a payload assembled by other means.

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

Create the GitHub Releases (`engine-<serial>`, `runtime-<serial>`) with `gh release create ... --latest=false`, upload the zips under exactly the file names the packager printed, and make the releases immutable. The installer release is the only one created with `--latest`, so `/releases/latest` remains the installer download. Immutable releases are enabled in the repository settings under **Settings > General > Releases** with the immutable releases option. Before uploading the next engine or runtime, open the prior release in GitHub and confirm it shows as immutable; also confirm `gh release view <tag> --json isImmutable` reports true when the API exposes the field. Download each asset from its public URL and compare its SHA-256 with the packager output. Clients see nothing yet: no manifest points at the assets.

CI repeats the publication checks after the manifest is committed. It sends a HEAD request to every signed GitHub Release asset URL and compares `Content-Length` with the signed size. Assets up to 32 MiB and the current engine or runtime target are downloaded and fully hashed. Rollback-only large assets are fully hashed on a deterministic one-in-four daily sample; on other days they receive the HEAD size check; the owner upload flow fully hashes every asset before publication, and later sampled hashes detect inconsistent immutable storage.

## 6. Release description file

`release-work/` and `notes/` are gitignored owner scratch locations: notes are inputs to signing, not files meant to be committed. Regenerate or copy them into scratch for each release; do not commit large zips or key material from those folders.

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
}
```

Relative paths are resolved from the description file. `sequence` counts releases (1 for the first, then one more for every new release id) and stays the same when a release is promoted from beta to stable. The tool writes `release.build` = 100000 + `sequence`, which Arc's update window shows next to the release id, for example "v2026.48.1 (100003)", and which stays above Arc's own build number (93916 for the pinned Arc). It must grow with every release on the channel. `rollout_percent` is required. The tool keeps the previous engine and runtime entries from `--existing` so a rollback target stays described. Published holds and the rollback directive are carried forward when the new description omits `holds` or `rollback`, which is why the example has neither. `holds` in the description adds serials; use `remove_holds` for serials to retire or `clear_holds: true` to start from an empty list. Set `rollback` explicitly to `null` to remove a rollback directive; a copied `"rollback": null` silently drops a published emergency rollback. This rule is deliberate: removing a hold or rollback must be visible in the description. The tool refuses a carried-forward hold that names the new release's own engine or runtime, and a carried-forward rollback whose `from` is the new release's engine, since either would make the release uninstallable; retire it with `remove_holds` or `"rollback": null`, or restate it in the description if that is really intended.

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

Dry-run output is the review summary: read `serial`, `release_id`, `rollout_percent`, `engine`, `runtime`, `holds`, `rollback`, `delegation_version`, `expires` and `warnings`. Run the same command without `--dry-run` to write `docs/update/v1/stable.json` and its readable sidecar `stable.payload.json`. Only the first manifest of a channel uses `--initial` in place of `--existing`; the command refuses to overwrite an output channel file that already exists.

The tool chooses a manifest serial of the form `3YYYYMMDDNN` (for example `32026112701`), or the existing serial plus one when that is higher. Engine serials remain unprefixed date serials such as `2026112701`, so the leading `3` keeps manifest and engine serials apart, and every new-scheme serial is above any serial issued under the old `YYYYMMDDNN` scheme. The tool refuses a serial, build, engine or runtime target that would go backwards, an `--existing` file from another channel, and a manifest that expires within 30 days. `--serial N` is available for controlled migrations only.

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

Stop a bad release: `hold` with `--rollout-percent 0` and `--hold <engine or runtime serial>` (artifact serials, not the manifest serial). Holds stop new downloads immediately. A staged copy is discarded at the next update check while Arc is open, which can be up to 8 hours later. Activation at Arc's next launch also checks the newest verified cached manifest before switching generations. If the staged generation is at least 4 hours old, activation first tries to fetch the manifest, at most once per hour of network checks, skipped when automatic updates are turned off, and limited to 3 seconds in total so Arc's launch is never held up longer; offline or slow launches use the cached manifest. A staged generation whose new engine or new runtime is held, or whose new engine is the source of a rollback directive, is discarded instead of activated (a rollback source is also quarantined; a hold is not, so lifting it lets clients take the build again). A client that staged the build less than 4 hours before the hold, has not checked since, and quits Arc can still activate it at the next launch. Holds never uninstall or roll back an already activated build. `rollout_percent` gates automatic checks only. A manual "Check for Updates..." can offer the release at any percentage, matching Chrome and Sparkle-style staged rollout behavior; use rollout 0 plus a hold to stop distribution. A manifest may opt into manual rollout enforcement with `release.rollout_applies_to_manual_checks: true`.

Emergency engine rollback: author a new description with `"rollback": {"from": <bad engine>, "to": <previous engine>}`, list both engines in `engine_assets` (the previous engine's kept `engine.json`), and sign it with `manifest update`. Clients follow it only when `from` lists `to` in `same_profile_as`; `from` is then treated as held.

Re-sign without a release, at least every 30 days and right after a delegation renewal: run `hold` with only the required options. It keeps the rollout and holds, takes a fresh serial, and embeds the delegation you pass:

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

The plan verifies the envelope with the client verifier, checks that the notes are exactly the signed `release.notes_html`, and checks every given zip against the signed size, SHA-256 and download file name. `--asset` is optional: omit all assets for a promote, hold, rollback-policy or re-sign publication that introduces no new binary. Move both the envelope and its readable sidecar together (`stable.json` and `stable.payload.json`, or the beta equivalents). It lists any target asset you did not pass under `target_assets_not_given_must_already_exist`; those must already be uploaded.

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
- `docs/release-notes/<id>.html`: a minimal HTML page with `<meta charset="utf-8">` and a `<title>`, containing the signed release notes fragment byte for byte

Commit those files on `main` and push. Do not commit to `pages` directly. The publication workflow verifies every envelope with the client verifier using the compiled-in production anchors, compares serials and target versions with the current `pages` tip, checks the notes byte for byte, checks the GitHub Release assets, and then creates a new `pages` commit whose root tree is exactly `docs/`. The push is not forced: if another publication wins the race, the workflow fails instead of overwriting it.

Until the production anchors are compiled into the helper, this workflow intentionally fails closed with the production-anchor error. CI never has signing keys and never needs repository secrets beyond `GITHUB_TOKEN`.

After the deploy, fetch `https://arc.axu.dev/update/v1/<channel>.json` and compare it byte for byte with the committed file. Also check the raw fallback, `https://raw.githubusercontent.com/AdamEXu/arc-alive/pages/update/v1/<channel>.json`.

For a local end-to-end exercise of the same publication checks, run:

```sh
python3 tests/test-ci-verify.py
```

The dry-run uses the fixed test-only anchors through the explicit `ARC_ALIVE_RELEASE_TOOL_TEST_ANCHORS=1` test path, signs a temporary `docs/` tree with the release tool, verifies a passing case, and checks that signature, monotonicity, notes, payload-sidecar, asset, expiry and missing-production-anchor failures are each rejected. Before relying on CI after changing release URLs, manually check one real HEAD request against github.com, for example `curl -sSIL -o /dev/null -w "%{http_code} %{size_download}\n" <asset-url>` or compare `Content-Length` on the final 302 target with the signed asset size; the local `--asset-root` mirror used in rehearsals does not exercise GitHub redirects.

## 10. Build and publish the installer zip

Engine-only and runtime-only releases need no installer release. At install time the installer fetches the live stable manifest, verifies it with the same trust chain as the updater, and uses it when its serial is newer than the embedded seed, downloading the engine and, when it differs from `Payload/`, the runtime it names. It falls back to the seed when the fetch or verification fails, the live serial is not newer, or the live release is outside the new install's rollout cohort. `--offline` uses only the seed and `Payload/`.

Rebuild the installer only when the installer scripts, the shell (`apply.sh`, `inject`), the pinned Arc or the root anchors change, or when the seed has expired and offline installs should work again. The `arc_builds` of the engine in the live and seed manifests must include the pinned Arc build, otherwise every new install stops; `scripts/make-installer.sh` refuses a seed manifest without it. After the stable manifest is live:

```sh
INSTALLER_TAG=installer-2026.48.1 \
SEED_MANIFEST=docs/update/v1/stable.json \
RUNTIME_ZIP=release-work/runtime-14/ArcAliveRuntime-1.4.0-14.zip \
scripts/make-installer.sh
```

`INSTALLER_TAG` is the new GitHub release the zip goes to; tags are `installer-<release id>`, one per installer build. The script also writes `docs/install`, the one-line install script served at `https://arc.axu.dev/install`, pinned to `https://github.com/AdamEXu/arc-alive/releases/download/<tag>/Arc-Alive-Installer.zip` with the zip's size and SHA-256. Never edit `docs/install` by hand: CI regenerates it with `scripts/make-install-script.sh` from the values it contains and refuses any difference. To regenerate it for an already uploaded zip, run `scripts/make-install-script.sh --tag <tag> --zip <downloaded Arc-Alive-Installer.zip>`.

The installer folder shown to users contains only the two `.command` files, `READ ME FIRST.txt` and `Payload/` (the runtime zip unpacked unchanged); `common.sh` and `seed-manifest.json` are in the hidden `.installer/` folder next to them, so `Payload/` stays byte-identical to the signed runtime. The script refuses a runtime zip that is not exactly the seed manifest's target runtime (size and SHA-256) and a helper or dylib that contains test-only controls. Upload `dist/Arc-Alive-Installer.zip` to a new immutable GitHub Release and mark it latest. The hyphenated name survives GitHub asset download naming unchanged. Put the SHA-256 the script prints into that release's notes, using the template below. Download it again from its public URL, compare the SHA-256, unzip it and run the installer once on a test account before announcing it.

Only after the zip is uploaded, commit `docs/install` on `main` and push. When the installer was built together with signed docs that are not published yet, commit `docs/install` with those signed docs in the same push. CI checks that the release asset it names exists with the same size and SHA-256 and that the file is exactly the generated script, then publishes it. `docs/install` affects only new installs; installed copies never read it. After the deploy, check that `curl -fsSL https://arc.axu.dev/install` is byte-identical to `docs/install` and that `bash -n` accepts the fetched copy. Then run the one-liner once on a test account.

Installer release notes template (replace the first line and the SHA-256):

````md
<One line: what this installer release is.>

Install: quit Arc, open Terminal and paste:

```sh
curl -fsSL https://arc.axu.dev/install | bash
```

Prefer not to pipe a download into bash?

1. Read it first: `curl -fsSL https://arc.axu.dev/install -o install-arc-alive.sh`, open and read the file, then run `bash install-arc-alive.sh`. The script is published from [`docs/install`](https://github.com/AdamEXu/arc-alive/blob/main/docs/install) in the repository.
2. Use the zip: download `Arc-Alive-Installer.zip` below, check it with `shasum -a 256 Arc-Alive-Installer.zip` against the SHA-256 below, unzip it and follow `READ ME FIRST.txt` in the `Arc Alive Installer` folder. The installer is not notarized: on macOS 15, open it once, choose Done, then choose Open Anyway in System Settings > Privacy & Security.
3. Build it from source: clone the repository and build the installer zip yourself, see [Building a release zip](https://github.com/AdamEXu/arc-alive#building-a-release-zip).

SHA-256 of `Arc-Alive-Installer.zip`: `<sha256>`
````

The installer is not code signed or notarized: anyone who can change the GitHub release or `docs/install` on `main` can change what new users run. Keep hardware-key two-factor authentication on the GitHub account.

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
10. No installer release is needed for an engine or runtime release. Rebuild it only for the cases in section 10.

## Cloudflare Pages setup

The one-time Pages and DNS setup documentation is `setup/CLOUDFLARE-PAGES.md`, outside `docs/`, so it is not copied into the published Pages tree. Update any setup links to that path.
