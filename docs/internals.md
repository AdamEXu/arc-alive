# Arc Alive internals

How the installer, patch and updater work, for developers and advanced users. Most people only need the [README](../README.md).

## How it works

Arc Alive lets Arc start and run as a normal signed-in browser after The Browser Company's account services are gone. The release installer uses one pinned, tested build: Arc 1.178.2 (93916), the last Arc release. It downloads the official zip, about 470 MB, from releases.arc.net, verifies the zip hash, the executable hash and The Browser Company code signature, and patches that pristine copy. The repository and installer package contain no Arc application code or assets.

If the download cannot be completed or verified, the installer can use the user's own Arc only when it exactly matches a known-good release. This includes networks whose filtering DNS blocks or blackholes releases.arc.net. A newer known-good Arc is used as the patch source instead of the pinned build, and a newer unknown official Arc is replaced by the pinned build. The official app is downloaded at install time rather than distributed in the installer.

The patch is one small dylib (`src/`, original Objective-C, no third-party code). The installer copies the verified Arc, adds an `LC_LOAD_DYLIB` load command for the dylib, and re-signs the copy with a local self-signed certificate. No second copy of Arc is kept: an unpatched Arc can lose the sign-in once Arc's servers shut down, and two Arcs confuse people.

The pinned build and its official download URL and hashes are in `pinned-release.txt`. Known-good fallback and advanced-use releases are 1.170.0 (89123), 1.171.0 (89666), 1.172.0 (90280), 1.172.1 (90370), 1.172.2 (90755), 1.173.1 (90936), 1.174.0 (91305), 1.174.1 (91404), 1.174.2 (91442), 1.174.3 (91540), 1.175.0 (91669), 1.176.1 (92241) and 1.178.2 (93916). Their exact executable hashes are in `known-releases.txt`.

## The one-line install script

Press Return when asked, and type your Mac password if asked (typing is hidden). Nothing else is needed: no Node, no Arc sign-in, and no Open Anyway step, because files downloaded with curl are not quarantined.

Prefer not to pipe a download into bash? In order of convenience:

1. Read it first: `curl -fsSL https://arc.axu.dev/install -o install-arc-alive.sh`, open and read the file, then run `bash install-arc-alive.sh`.
2. Use the zip: download `Arc-Alive-Installer.zip` from the [latest release](https://github.com/AdamEXu/arc-alive/releases/latest), check it with `shasum -a 256 Arc-Alive-Installer.zip` against the SHA-256 in the release notes, unzip it and open `Install Arc Alive.command` (macOS 15 needs the Open Anyway step described below).
3. Build it from source: clone this repository and build the installer zip yourself with `scripts/make-installer.sh`, see [Building a release zip](#building-a-release-zip).

The script is [`docs/install`](https://github.com/AdamEXu/arc-alive/blob/main/docs/install) in this repository, so anyone can review the exact file; CI publishes it unchanged to arc.axu.dev only after checking that it passes `bash -n`, is exactly what `scripts/make-install-script.sh` generates, and that the zip it names matches its size and SHA-256. It checks for a Mac with Apple silicon, downloads `Arc-Alive-Installer.zip` over HTTPS from one pinned installer release (not `/releases/latest`) into a private temporary folder, checks the SHA-256 written into the script, unzips it with `ditto`, runs `Install Arc Alive.command` with input from the terminal so its prompts work and with `ARC_ALIVE_LAUNCHED_BY=curl`, so the installer does not ask to close a window that stays open and its failure messages show the command to run again, deletes the temporary folder and exits with the installer's status. It never uses sudo. The whole script is one function called on its last line, so a cut-off download runs nothing. Installer options go after `bash -s --`, for example `curl -fsSL https://arc.axu.dev/install | bash -s -- --offline`. For tests only, `ARC_ALIVE_INSTALL_TEST=1` together with `ARC_ALIVE_INSTALL_TEST_URL` downloads the zip from another URL, `file://` included; the SHA-256 is still checked.

## The installer

Do not run the installer from a source checkout. The zip contains one folder named `Arc Alive Installer` with:

- `Install Arc Alive.command`
- `Uninstall Arc Alive.command`
- `READ ME FIRST.txt`
- `Payload/`: the prebuilt patch, `apply.sh` and the helpers, exactly as in the signed runtime
- `.installer/` (hidden): the shared `common.sh` and the seed manifest, used by both commands
- optionally `Engine/`: a replacement `ArcCore.framework` and its precomputed tree hash

`READ ME FIRST.txt` lists the steps for zip users. In short: quit Arc, then open the installer. No Arc sign-in is needed. On macOS 15, right-click and Open usually does not work for the unnotarized installer: open it once, choose Done, then choose Open Anyway in System Settings > Privacy & Security and confirm. If Terminal asks for Downloads folder access, choose Allow.

Either way, the Terminal window shows a header, one confirmation, and short progress lines:

```
Arc Alive installer

Press Return to install, or press Control-C to cancel.
Downloading Arc... 100%
Installing...
Done. Open Arc as usual.
```

That is the one-line install, whose failure messages end with the command to run again. Opened from the zip, the confirmation says "close this window" instead of Control-C, the run ends with "Press Return to close this window." and failure messages say to open the installer again.

Everything else (versions, hashes, paths, engine versions, tree hashes, `apply.sh` output) goes to `~/Library/Logs/Arc Alive/install-<date>.log`; the newest 20 logs are kept. The log path is shown only when something fails, together with one sentence saying what to do. A line appears before each password prompt (see [Signing](#signing) and [Keychain](#keychain)); a wrong password is asked for again, up to three times.

The installer:

1. Checks Applications and the home folder are on the same volume and writable, and probes inside `/Applications/Arc.app` so missing App Management permission is found before anything changes (it then opens System Settings at Privacy & Security > App Management).
2. Recovers from an interrupted run (see below).
3. Compares the existing Arc build number with the pinned build. A newer known-good untouched Arc is patched instead of the download. An Arc Alive already built from a newer Arc in the current store is kept: the run rechecks the store and the app's signature, and stops if the app was changed rather than replace it with the older pinned build. An intact Arc Alive in the current store built from an older Arc also stays on that Arc version; if its signature no longer verifies, it is rebuilt from the pinned Arc. A newer Arc that is not known-good but still carries an intact The Browser Company signature is replaced by the pinned release (a logged warning, since it downgrades the Arc app); any other newer Arc stops the run. After the store is prepared, an existing Arc whose Chromium engine is newer than the store engine stops the run before anything changes. A bundle at `/Applications/Arc.app` that is not Arc stops the run. If `/Applications/Arc.app` is missing but `~/Applications/Arc.app` is Arc, the run stops and asks the user to move it, so no official Arc stays where the Dock can still open it.
4. Logs whether `StorableAuthState.json` holds a saved session. None is needed: without one the patched Arc starts with a stable local user (see [Hooks](#hooks)).
5. When Arc Alive is installed, refuses a package whose engine is older than the installed one (an older engine can discard profile data, see below), and when the installed copy is already this exact build (same `apply.sh`, `inject`, dylib, engine tree and Arc release, recorded as `build-id` in `keepalive-install.txt`) and its signature verifies, only rechecks the keychain grant, cleans up and stops.
6. Checks for about 3.5 GB of free space (3 GB once the zip is downloaded), then asks for Return.
7. Gets the pinned Arc: from `Arc-original.app` kept by an earlier installer version if it verifies, else from a verified zip already at `~/Library/Application Support/Arc Alive/Arc-1.178.2-93916.zip`, else by downloading it, resuming a partial download in `download.tmp`. The zip SHA-256 is checked once (with `openssl`), and a download that does not match is retried once from scratch. The zip is extracted with `ditto`, and the extracted app's version, executable SHA-256 and complete The Browser Company signature and team ID are verified once. The signature check is strict; the only additions it tolerates are the unsealed `Icon\r` file and the custom-icon flag in the bundle's root Finder info that applying Arc's own app icon leaves, and only if a temporary copy without them passes the strict check.
8. If the download fails, falls back to the Arc already in Applications (or `--app`) only when its version, build, executable hash and official signature exactly match a known-good release. Otherwise it stops before changing Arc.
9. Builds the patched copy in a temporary folder with `apply.sh`: an APFS clone of the source and engine, the engine compatibility check, the dylib, and the signatures.
10. Waits for Arc to quit.
11. Atomically exchanges the copy with `/Applications/Arc.app` (`renameatx_np` with `RENAME_SWAP`), so the path the Dock, default browser and Spotlight use never disappears. If the swap is refused, nothing in Applications changes.
12. Verifies the copy in place (`build-id` and a deep signature check). If that fails, swaps the previous Arc back. Otherwise the previous Arc goes to the Trash as `Arc (replaced) <date>.app`.
13. If Dia is on the Mac and the user said yes, replaces Arc's data with Dia's (see [Bringing data back from Dia](#bringing-data-back-from-dia)).
14. Grants the copy access to the existing "Arc Safe Storage" keychain item. The grant only adds entries.
15. Deletes the downloaded zip and moves copies kept by earlier installer versions to the Trash, with one line of output: `Arc-original.app`, `Arc-original saved *.app`, `Arc-previous *.app`, standalone `Arc Alive.app` or `Arc Keep-Alive.app` copies in either Applications folder, and an official `~/Applications/Arc.app` next to the installed one.

Updating to a package with a newer patch or engine downloads the pinned Arc again (about 470 MB) and rebuilds from it, since no official copy is kept.

A run interrupted between the swap and the move to the Trash leaves a bundle named `.Arc Alive new.<pid>.app` (or `.Arc Alive original restoring.<pid>.app` for the uninstaller) in Applications. The next installer or uninstaller run deletes a patched one, moves any other Arc back to `/Applications/Arc.app` if that is missing, and otherwise moves it to the Trash. Temporary `work.*` folders left by a killed run are removed.

`/Applications` and the home folder must be on the same volume; every move is a rename.

`--offline` skips the download and uses only an already verified zip or a known-good local Arc. `--app /path/to/Arc.app` names a known-good Arc to fall back on; after a successful install it is moved to the Trash. `KEEPALIVE_DOWNLOAD_URL` overrides the download URL and `ARC_ALIVE_DEST` the destination app, for tests; `KEEPALIVE_SKIP_KEYCHAIN_GRANT=1` and `KEEPALIVE_SKIP_LSREGISTER=1` skip those steps.

## Bringing data back from Dia

When Dia is on the Mac, meaning both `Dia.app` in either Applications folder and its data in `~/Library/Application Support/Dia/User Data`, the installer asks once, before changing anything:

```
Bring your tabs and logins over from Dia? This replaces your current Arc data. (y/N)
```

The default is No. On yes, after Arc is installed and before it is opened, the installer waits for Arc and Dia to quit and runs `bin/arc-alive-import dia`. Dia's data replaces Arc's; nothing is merged. On success it prints `Your Dia tabs and logins are now in Arc.`; on failure one sentence plus the log path, and Arc's data is as it was.

What comes over:

- Spaces from every Dia profile (temporary sign-in profiles excluded), in order, as Arc spaces.
- Favorites (as Arc's favorites), pinned tabs with nested folders and split views, and open tabs, with URLs, page titles, custom titles and emoji icons.
- The browsing data of the first Dia profile, copied into Arc's `Default` profile: history, bookmarks, cookies, saved passwords, autofill and cards, site data, extensions and preferences. "Arc Safe Storage" is given Dia's Safe Storage secret, so cookies, passwords and protected preferences decrypt unchanged.
- `StorableAuthState.json` from the current Arc profile, so Arc Alive keeps the same local user. `local-user.json` is never touched.

What is skipped and listed in the log: Dia chats, tasks and AI sessions; link rules; live folders and meeting groups (kept as plain folders with their current tabs); folders among open tabs or favorites and split views among favorites (their tabs are kept, flattened); addresses Arc cannot open (such as `dia://`); and the browsing data of further Dia profiles, whose tabs still arrive in their own spaces, because Arc gets one browsing profile.

How it works (`importer/`): one Arc writer and one reader per source browser, joined by a browser-neutral snapshot, so other Arc-like browsers can be added as readers. The Dia reader reads "Dia Safe Storage" once through the Security framework (macOS asks for the login password: enter it and choose Allow), derives each database key in memory (Chromium's OSCrypt PBKDF2 step, then HKDF-SHA256 with a per-database label; the label key is found in the installed Dia at run time, never shipped), copies `tabs.db` with its `-wal` and `-shm` files into a private work folder under `~/Library/Application Support/Arc Alive`, and opens the copy with SQLCipher. Nothing secret is written anywhere. SQLCipher 4.20.0 is built from pinned source by `importer/scripts/build-sqlcipher.sh` with Apple's CommonCrypto and linked statically; its license is in `importer/third_party/sqlcipher/`.

The writer builds the complete new profile (`StorableSidebar.json`, `StorableWindows.json` with fresh UUIDs, Chromium files) next to the old one and checks every reference, then renames the old profile to `~/Library/Application Support/Arc Alive/Arc profile before import <date>`, renames the new one into place and only then updates "Arc Safe Storage". Updating the item only adds; a missing item is created with Arc on its access list, and the installer's keychain grant runs afterwards. If any step fails, the old profile is put back (a failed second import puts the first import back), and if even that fails the installer says where the old profile is and puts it back on its next run. A run that was killed half way is undone by the next installer run, whatever the answer to the Dia question, or by `arc-alive-import recover`; its work folder is removed then too. Only one import runs at a time. The record is `import-pending.json` in the same folder.

The old profile is kept only until Arc opens with the imported data: 45 seconds after Arc finishes launching, if the imported spaces are still in the sidebar, the dylib deletes it and the record. Running the import again before Arc was opened keeps the original Arc profile aside rather than the earlier import. `arc-alive-import restore` puts the old profile back while the record exists, with Arc quit. Once Arc Safe Storage holds Dia's secret, cookies and passwords in the old profile no longer decrypt, which is why it is not kept longer; `restore` says so when it applies. Uninstalling Arc Alive before Arc was opened keeps the old profile and prints where it is, since nothing deletes it without Arc Alive.

Tests: `importer/scripts/test-importer.sh` (key derivation vectors, a synthetic SQLCipher TabStore, Arc output shapes, and an end-to-end run with a fake home and a temporary keychain opened by path; it fails if the keychain search list changes) and `tests/test-import-cleanup.sh` for the dylib side.

## Uninstalling and profile data

Arc Alive keeps its engine and updates in `/Users/Shared/Arc Alive`. Never delete that folder by hand: Arc loads code from it, and if it is missing another account on the Mac could recreate it. Use `Uninstall Arc Alive.command` instead.

Open `Uninstall Arc Alive.command` and press Return. It restores the official Arc as `/Applications/Arc.app`: an `Arc-original.app` kept by an earlier installer version if it verifies, otherwise the pinned Arc downloaded again from releases.arc.net and verified like the installer does. The swap is atomic, the restored app's signature is checked in place, and the patched copy goes to the Trash. If the official Arc cannot be downloaded, the uninstaller says in one sentence that the official Arc stops working after December 22, 2026, and moves the patched Arc to the Trash without a replacement. Either way it deletes Arc Alive's `config.json`, any downloaded zip and copies kept by earlier versions. It removes `Profile Backups` only when that folder is empty, keeps real profile backups, logs and the Arc profile, and deliberately keeps `local-user.json` so a reinstall can restore the same stable local user id. Keychain access entries and the signing certificate are left in place.

Arc Alive keeps no profile backups. A newer replacement engine can upgrade profile databases to a format the official engine does not read. The restored Arc 1.178.2 ships Chromium 159.0.8154.113. After a newer engine has run, an older official engine silently discards and recreates `Web Data`: form autocomplete entries, saved addresses and cards, and every search engine and site-search shortcut beyond the built-in list are lost. The default search engine setting, extensions, cookies, saved passwords and history survive. When a replacement engine was installed, the uninstaller points to the profile backup; restore it before opening the official Arc if that data matters.

## Building a release zip

The installer zip is built from a published runtime asset and the signed manifest that names it (see `scripts/RELEASING.md`, section 10):

```sh
INSTALLER_TAG=installer-V SEED_MANIFEST=docs/update/v1/stable.json RUNTIME_ZIP=/path/to/ArcAliveRuntime-V-N.zip scripts/make-installer.sh
```

`INSTALLER_TAG` is the GitHub release the zip will be uploaded to. After writing the zip, the script runs `scripts/make-install-script.sh`, which writes `docs/install` with that release's download URL, the zip size and its SHA-256. A local build that is not going to be published can pass `INSTALL_SCRIPT_OUT=/some/scratch/install` to leave `docs/install` alone.

`RUNTIME_ZIP` must be byte for byte the runtime asset that the seed manifest's release targets, and its helper and dylib must be release builds; the script refuses anything else. `Payload/` is that runtime unchanged. The visible installer folder contains only the two `.command` files and `READ ME FIRST.txt`; support files live inside `Payload/`. The engine is not in the zip: the installer downloads it from the GitHub release named by the manifest and verifies it. The zip is written to `dist/`. The install path in the release package uses only base macOS tools plus the prebuilt helpers in the package. It does not use Python, clang, make, xxd, otool, lipo or nm.

`apply.sh` remains available for advanced use after `make`:

```sh
./apply.sh /Applications/Arc.app /path/to/output.app
ARCCORE=/path/to/ArcCore.framework ./apply.sh /Applications/Arc.app /path/to/output.app
```

The source app is never modified. Run it while logged in to the Mac's desktop, not over SSH, because Keychain access can ask for the login keychain password.

Requirements and consequences:

- No sign-in is needed. A profile with a saved signed-in session keeps that user id. A profile without one gets a stable local user id in `~/Library/Application Support/Arc Alive/local-user.json`, plus a completed-onboarding local session.
- The copy uses the official app's "Arc Safe Storage" Keychain key, so saved cookies and passwords keep working and Chromium's protected settings stay valid.
- Sync, Boosts sharing, Easels, Arc Max and iCloud sidebar sync do not work. Local tabs, spaces, folders and profiles do.
- Run the copy on the Mac and user account the profile was last used on, with the same login keychain. Chromium protects security-relevant preferences with hashes encrypted by the Keychain key, plus legacy machine-bound MACs. If they do not validate it resets those preferences, which uninstalls extensions and deletes their folders.
- The copy is signed with a local self-signed certificate, without the hardened runtime.

## Configuration

`~/Library/Application Support/Arc Alive/config.json` holds only the settings you change; everything else comes from `config.default.json`, which is compiled into the dylib, so later runtimes can change the defaults. `apply.sh` creates it as `{"version": 2}` when it does not exist. For migration, when the older `~/Library/Application Support/Arc Keep-Alive` folder exists and no new config exists, both `apply.sh` and the dylib keep using the old folder. `ARC_KEEPALIVE_CONFIG` overrides the path. Values in the file are merged over the defaults: objects key by key, other values (arrays included) replace the default.

Older installers copied the whole default config into `config.json`. At launch the dylib recognizes such a copy (a version 1 file with every top-level key of a default that was once shipped, all listed in `config.history.json`), rewrites it as version 2 with only the values that differ from that default, and keeps the original as `config.json.before-sparse`. When `config.default.json` changes, append the new version to `config.history.json`; `tests/test-config.sh` enforces this.

Every network hook is "redirect target, default disabled": a service whose `redirect` is `null` is cut off inside the Arc process; setting `redirect` to a base URL sends that service's requests to a self-hosted backend instead.

| Key | Meaning |
|---|---|
| `extraArguments` | Switches added to Arc's command line. `--use-mock-keychain` here is ignored (older configs had it); use `keychain.mode`. |
| `keychain.mode` | `real` (default): use the login keychain's "Arc Safe Storage" key, refuse to start if it cannot be read. `mock`: run Chromium on its fixed test key (`--use-mock-keychain`). Only for a profile that has never run on the real key: on an existing profile it resets protected settings and loses cookies and passwords. |
| `hostResolverRules` | `true` (default) adds a `--host-resolver-rules` switch for the engine, see below. A rules switch already on the command line is kept, after ours. |
| `auth.mode` | `local` (default) rebuilds the signed-in user locally. Existing sessions are kept complete and mirrored to the stable local-user store; if no usable session exists, that store restores the same identity into a completed-onboarding session. Anything else leaves Firebase Auth alone. |
| `auth.stateFile` | Alternative path to `StorableAuthState.json`. |
| `cloudKit.enabled` | `false` (default) replaces CloudKit with an offline stand-in. |
| `featureFlags.overrides` | LaunchDarkly flag values pinned in the local flag cache. |
| `services.<name>.hosts` | Host names (`*.` prefix matches subdomains) belonging to the service. Blocked or redirected in the Arc process only. The most specific pattern decides which service a host belongs to. |
| `services.<name>.engineHosts` | Hosts the engine backstop makes unresolvable while the service is blocked. Defaults to `hosts`. Chromium glob syntax (`*` anywhere). |
| `updates.channel` | `stable` (default) or `beta`. Write `{"updates":{"channel":"beta"}}` into `~/Library/Application Support/Arc Alive/config.json` to put a client on beta. |
| `updates.ui` | Update user-interface settings object; normally left at the default. |
| `services.<name>.redirect` | `null`: blocked. URL: requests are rewritten to this scheme, host, port and path prefix. For `firestore` the host and port become the gRPC endpoint (`http://` turns TLS off); `sparkle` ignores its redirect and stays blocked; for `sentry` it is the DSN. For services fetched by the engine loader (`arcContent`, `blockLists`, `arcMax`) the original path is appended, e.g. `<redirect>/web_content_behavior.json`. |

## Local Network

macOS 15 gates outgoing TCP and UDP connections to local-network addresses. The untouched Arc 1.178.2 bundle has no `NSLocalNetworkUsageDescription` and no multicast entitlement, so `apply.sh` adds a Local Network usage description before re-signing. macOS does not require the multicast entitlement on macOS, and no Bonjour service list is added because Arc does not declare one. Direct LAN addresses, such as a router or NAS page, are the cases this is meant to repair.

The patched copy has a different designated requirement from the official Arc, so macOS can treat it as a new app for this permission even if the official Arc was previously allowed. The first time Arc opens a local-network address, choose Allow if macOS asks. That first connection can fail before the answer is recorded; reload the page after allowing. If no prompt appears or the page still reports `ERR_ADDRESS_UNREACHABLE`, open System Settings > Privacy & Security > Local Network and turn on Arc. If Arc is not listed, quit Arc, open it again and load the local address once more; macOS adds an app there only after it attempts a local-network connection. Rebuilds signed with the same Arc Alive local certificate keep the same designated requirement, so the choice should survive them.

## Keychain

Chromium (`components/os_crypt/async/browser/keychain_key_provider.mm`, `components/os_crypt/common/keychain_password_mac.mm`) derives its OSCrypt key from the generic password item service "Arc Safe Storage", account "Arc" in the login keychain (the file-based keychain, through `SecItemCopyMatching` without the data-protection keychain). The key encrypts cookies and saved passwords and, since `kEncryptedPrefHashing` (`services/preferences/tracked/`), also the hashes of tracked preferences in `Secure Preferences`. When an encryptor is available and a stored encrypted hash does not decrypt to the expected value, the preference counts as changed and is reset; the legacy machine MAC is only consulted when no encrypted hash is stored (`PrefHashStoreTransactionImpl::CheckValueInternal`). So a different key, including the mock keychain's fixed `mock_password`, resets every protected preference on the first launch, and a missing item would make Chromium create a new random key with the same result.

The item's access list, as created by the official app, allows decryption only by `/Applications/Arc.app` with TBC's Developer ID requirement (team `S6N382Y83G`), and its partition list holds only `teamid:S6N382Y83G`. An ad hoc signed copy fails both: a silent read returns `errSecAuthFailed`, an interactive read makes macOS ask for the login keychain password.

`apply.sh` therefore runs `build/keychain-grant` (`helper/keychain-grant.m`), which adds the copy's designated requirement to the item's decrypt ACL and the copy's partition ID for both slices to the partition list, keeping the official app's entries, then saves the access list with the login keychain password. It prompts for that password in Terminal, and only when something has to be added. The secret itself is never read.

The partition ID is what makes rebuilds ask again. securityd assigns `teamid:<team>` only to code signed with an Apple-issued Developer ID or Development certificate; for anything else, including the local certificate, it is `cdhash:<hash>`, which changes with every rebuild that changes any signed file (a new dylib or engine). The decrypt ACL entry stays valid across such rebuilds when the copy is signed with the local certificate, but the partition list needs the new cdhash, so `apply.sh` asks for the password once per changed build. Without the grant the copy's first launch shows the macOS dialog described below.

What the user sees: in the installer, the line `Enter your Mac password so Arc keeps your saved logins. Typing is hidden.` and a `Password:` prompt (the installer sets `KEEPALIVE_PASSWORD_PROMPT`; standalone `apply.sh` asks `Login keychain password (to let the keep-alive copy read "Arc Safe Storage"):`), then no Keychain dialogs. A wrong password is asked for again up to three times, after which `keychain-grant` exits with status 4. If the grant was skipped or failed, the first launch shows macOS's dialog "Arc wants to use your confidential information stored in "Arc Safe Storage" in your keychain" with a password field; entering the login password and choosing **Always Allow** has the same effect. If the key cannot be read (dialog denied, item missing while a profile exists), the copy shows "Arc Alive cannot start" and quits without touching the profile.

Profiles that already ran under an earlier version of this patch (which used the mock keychain) have their protected preferences re-signed with the mock key. The first launch on the real key resets them once more, so anything reconfigured since (reinstalled extensions, search engine) is lost again; restoring `Secure Preferences` and `Extensions/` from a backup made while the official app was in use avoids that. Cookies and passwords saved under the mock key do not decrypt; those saved by the official app do again.

`apply.sh` output is deterministic, so re-applying the same build to the same Arc gives the same cdhash; `keychain-grant` then finds nothing to add and does not ask.

## Signing

`apply.sh` signs every nested binary and the app with the identity "Arc Alive Local Signing" from the login keychain (`signing-identity.sh`), and pins the app's designated requirement to that certificate:

```
identifier "company.thebrowser.Browser" and certificate leaf = H"<certificate SHA-1>"
```

Every build signed by the same certificate has this requirement, while its cdhash changes with any changed file. Signatures carry no signing time (`--signing-time=none`), so an unchanged rebuild keeps its cdhash. Apps that recognise a browser by its code signature, 1Password among them, see the same app after a rebuild; with ad hoc signing each rebuild looked like a different, unsigned app (1Password then asked for its password and reported "Chrome has an update available").

First run: if the identity does not exist, `signing-identity.sh` creates an RSA 3072 certificate (20 years, extended key usage code signing) with `/usr/bin/openssl` in a private temporary folder, imports it with its private key into the login keychain (key marked non-extractable, `codesign` on its access list) and deletes the temporary files. The private key exists only in the login keychain. Then Terminal asks for the login keychain password (in the installer: `Enter your Mac password to finish setting up Arc Alive. Typing is hidden.` and `Password:`), which puts Apple's tools on the key's partition list so `codesign` can use it without a dialog. If the identity cannot be created or used, `apply.sh` signs ad hoc as before.

Prompts the owner sees:

| Run | Prompts |
|---|---|
| First run with this version | `...to finish setting up Arc Alive`, then `...so Arc keeps your saved logins` |
| Rebuild with any changed file (new patch or engine) | `...so Arc keeps your saved logins` (new cdhash for the partition list, see [Keychain](#keychain)) |
| Same build again | none |

1Password: after the first build signed with the certificate, open the copy, unlock 1Password once in its browser extension, and if 1Password still does not connect, add the copy in 1Password > Settings > Browser. Later rebuilds keep the same requirement and should not ask again. This was not verified with 1Password itself.

The certificate is in Keychain Access under the login keychain, My Certificates, as "Arc Alive Local Signing", marked "not trusted". An existing legacy certificate named "Arc Keep-Alive Local Signing" is still reused rather than replaced. Either way, "not trusted" is expected: code signing does not need it trusted, and its trust settings should be left alone. To remove it, delete it there together with its private key, or run `security delete-identity` with the certificate name. The next `apply.sh` run then creates a new certificate, so the copy gets a new requirement and 1Password and the Keychain ask once more.

`KEEPALIVE_SIGNING_IDENTITY` selects another identity, or `-` for ad hoc. With an Apple Development certificate (free with an Apple ID in Xcode) the partition ID is `teamid:<team>`, so rebuilds would need no Keychain password at all; this is untested.

Because `codesign` may use the key without asking, any program running as the user can sign code with this identity and so satisfy the copy's Keychain requirement. That adds no exposure: the copy runs without the hardened runtime and library validation, so such a program can already load code into it.

## Hooks

| Problem | Hook | Layer |
|---|---|---|
| The re-signed app is not on the "Arc Safe Storage" item's access list. | `apply.sh` adds it (see [Keychain](#keychain)). At load time the dylib checks that the key is readable without a prompt; if not, it lets macOS ask, and if that fails it shows an alert and quits before Chromium starts. | `apply.sh`, dylib constructor |
| Launch switches (`--disable-software-updater`, resolver rules below) | Re-executes the process at load time with the switches appended; Arc checks these switches and forwards them to the engine. Re-exec is used because Swift's `main` captures argv before any injected code could extend it. | dylib constructor |
| CloudKit throws `containerIdentifier can not be nil` and aborts, because the iCloud entitlement is gone. | `+[CKContainer defaultContainer]` and `containerWithIdentifier:` return an offline container subclass: account status "no account", databases drop operations. Arc logs that CloudKit setup failed and carries on. CloudKit warns that subclassing is unsupported; it is still accepted on macOS 15. | Obj-C swizzle |
| Firebase cannot read its Keychain group, so there is no current user and Arc discards the session; sign-ups are closed. | Before Arc reads `StorableAuthState.json`, local auth mode creates a stable local user in the Arc Alive config folder and writes a complete completed-onboarding session when none exists. Existing sessions keep their uid, have missing user fields repaired in place, and are mirrored to `local-user.json`; if the session later disappears, the same uid, name, email and avatar are restored. `-[FIRAuth getUser:error:]` and `getStoredUserForAccessGroup:error:` return a `FIRUser` decoded by Firebase's own `initWithCoder:` from an archive built from `session.user`, with a local unsigned ID token valid until 2100. User saves and stored-user removal are no-ops; token refresh (`fetchAccessTokenForcingRefresh:callback:`), auto refresh scheduling and `reloadWithCompletion:` never reach the network. | Obj-C swizzle |
| Sign-out and account changes need Arc's servers. | The application `signOut:` action and SDK-initiated forced sign-out are ignored. Arc's own Sign Out, Change Email, Change Name, Reset Password and Delete Account menu items are hidden and disabled (web page menus and `<select>` popups are never touched), and the Settings account "..." button is hidden when every item in its menu is. Account update and deletion methods fail immediately rather than hanging. | Obj-C swizzle |
| Firestore sync (and remote wipes) | Firestore settings get the redirect host, or a host under the reserved `.invalid` TLD when disabled, and every instance has its network disabled; `enableNetwork` is a no-op. `disableNetwork` alone still let the gRPC channel connect once. When Firestore has no cached `users/{uid}` document, the snapshot is answered locally with the member name, email, avatars and creation timestamp so Arc's remote-user conversion succeeds; a cached document is used as is. The answer has no `id` field, because Arc takes the id from the document path and Firestore rejects a document whose fields collide with it. The stale conversion-failure marker and the cleanup feature flag are disabled. | Obj-C swizzle |
| Arc's custom app icon writes an unsealed `Icon\r` file into its own bundle and sets the custom-icon flag in the bundle's root Finder info, after which strict code-signature validation rejects the copy. | `-[NSWorkspace setIcon:forFile:options:]` is suppressed only for the main bundle path; at launch an existing empty `Icon\r` file is removed and the custom-icon flag is cleared (other Finder info, such as a label, is kept). The tradeoff is that custom Finder icons cannot be set on the patched copy; strict signature validity is kept instead. | Obj-C swizzle |
| LaunchDarkly could deliver `arc-force-sign-out-enabled` or the farewell dialog. | LD requests are blocked like other services, so the SDK serves its cached flags. Reads of the cache (`-[NSUserDefaults dataForKey:]` for `flags-*` keys in `com.launchdarkly.client*` suites) are rewritten so the configured overrides win, even if a bad value had been cached before. Values a live server streams are not rewritten, so a `services.launchDarkly.redirect` server must not send `true` for these flags. | Obj-C swizzle |
| Sparkle update checks | `startUpdater:` returns success without starting; check methods are no-ops. The Sparkle hosts are always blocked; updates come from Arc Alive's own updater. | Obj-C swizzle |
| Sentry | `+[SentrySDK startWithOptions:]` / `startWithConfigureOptions:` do nothing unless a DSN redirect is set. | Obj-C swizzle |
| Firebase, LaunchDarkly, Sparkle, Sentry, Datadog, Segment HTTP traffic | An `NSURLProtocol` added to every `NSURLSession` configuration fails requests to the listed hosts with "not connected to the internet", or forwards them to the redirect. SDKs treat this as offline. | Obj-C swizzle |
| Datadog NTP (UDP) and gRPC name lookups bypass the URL system | `getaddrinfo` and `CFHostCreateWithName` are interposed; lookups of blocked hosts fail. | dyld `__interpose` |

| ArcCore's own URL loader fetches remote config (`content.arc.net`), ad-block lists (`dia-blocklists-release.diabrowser.engineering`) and favicons through Chromium's network service, a helper process the hooks above never see. | `-[ArcBrowserApplication loadUrl:withDelegate:]` and `-[ArcBrowserContext loadUrl:withDelegate:]` rewrite the configuration's URL before the engine starts the load: to the redirect, or to `blocked.keepalive.invalid`, which the resolver rules below make unresolvable. The app's delegate then gets the engine's own failure, `didFail:withError:` with -105 (`ERR_NAME_NOT_RESOLVED`), and Arc falls back to its cached and bundled copies. Other URLs pass unchanged. | Obj-C swizzle |
| Anything else the engine might send to a vendor host (redirect chains, ArcCore's Sentry tunnel for WebUI, vendor pages in tabs) | `--host-resolver-rules` maps every `engineHosts` entry of each blocked service, and `*.keepalive.invalid`, to `~NOTFOUND`. Chromium forwards the switch to its network service, so lookups fail before any DNS query leaves the machine. Redirected services are left out. | launch switch |

Only the main Arc process loads the dylib. Chromium child processes (renderers, GPU, network service) are otherwise untouched and browse normally.

### Resolver rules and ordinary browsing

The rules apply to tabs too, so they are narrower than the in-process lists. Blocked in tabs: `content.arc.net`, `resources.arc.net` (help centre), `start.arc.net`, the release hosts, `*.diabrowser.engineering` (Arc Max and block-list APIs, not Dia's website), `*.browserinternal.com`, TBC's Cloud Functions (`*-bcny-arc-server.cloudfunctions.net`), TBC's Sentry ingest host and LaunchDarkly's mobile-SDK host. Those pages and APIs are TBC's own and stop working on 2026-12-22 anyway.

Left resolvable on purpose: `arc.net` and `www.arc.net` (public web pages), and hosts shared with ordinary websites: `securetoken.googleapis.com`, `identitytoolkit.googleapis.com`, `firestore.googleapis.com`, `firebasestorage.googleapis.com` (sign-in and data for any Firebase web app), the other LaunchDarkly, Sentry, Datadog and Segment hosts (used by many sites' own scripts). Arc's SDKs for those run in the main process, where the hooks above block them; the engine was never seen contacting them. Add hosts to `engineHosts` to block them in tabs as well, at the cost of breaking sites that use those services.

## Contributing and testing

For small local changes, run `scripts/test-quick.sh`. It builds the project, importer and updater, checks shell syntax and shellcheck diagnostics, runs the configuration tests, runs the pure updater and importer unit tests, and verifies the release tooling fixture. With a warm build it should finish well under a minute.

Before any release, run `scripts/test-full.sh` and require it to pass. It runs the complete local suite: both builds, every `tests/*.sh` integration test, `tests/test-ci-verify.py`, the importer suite and the updater suite. Independent suites run in parallel with separate temporary directories, while the keychain search list is checked before and after the run. CI runs the same full checks for pull requests and manual runs.

Swift test and release build products are kept in `/Volumes/T9/cache/arc-alive-build` when that volume exists, otherwise in `~/.cache/arc-alive-build`. Set `ARC_ALIVE_BUILD_ROOT` to use a different persistent build cache.
