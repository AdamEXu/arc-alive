# Arc Alive

Arc Alive lets Arc start and run as a normal signed-in browser after The Browser Company's account services are gone. The release installer uses one pinned, tested build: Arc 1.174.3 (91540). It downloads the official zip, about 440 MB compressed, from releases.arc.net, verifies the zip hash, the executable hash and The Browser Company code signature, and patches that pristine copy. The repository and installer package contain no Arc application code or assets.

If the download cannot be completed or verified, the installer can use the user's own Arc only when it exactly matches a known-good release. This includes networks whose filtering DNS blocks or blackholes releases.arc.net. The installer never replaces Arc with an older build: a newer known-good Arc is used as the patch source, and a newer unknown Arc stops the installation so the installer can be updated. The official app is downloaded at install time rather than distributed in the installer.

The patch is one small dylib (`src/`, original Objective-C, no third-party code). The installer copies the verified Arc, adds an `LC_LOAD_DYLIB` load command for the dylib, and re-signs the copy with a local self-signed certificate. The pristine pinned app is kept as the uninstaller's rollback copy.

This project is not affiliated with or endorsed by The Browser Company.

The pinned build and its official download URL and hashes are in `pinned-release.txt`. Known-good fallback and advanced-use releases are 1.170.0 (89123), 1.171.0 (89666), 1.172.0 (90280), 1.172.1 (90370), 1.172.2 (90755), 1.173.1 (90936), 1.174.0 (91305), 1.174.1 (91404), 1.174.2 (91442) and 1.174.3 (91540). Their exact executable hashes are in `known-releases.txt`.

## Installing

Use a release zip, not a source checkout. The zip contains one folder named `Arc Alive Installer` with:

- `Install Arc Alive.command`
- `Uninstall Arc Alive.command`
- `READ ME FIRST.txt`
- the prebuilt patch payload
- optionally a replacement `ArcCore.framework` engine

Read `READ ME FIRST.txt` first. In short: quit Arc, then open the installer. A saved sign-in is kept when present, but is no longer required. On macOS 15, right-click and Open usually does not work for the unnotarized installer. Open it once, choose Done rather than the highlighted Move to Trash, then open System Settings > Privacy & Security, scroll down and choose Open Anyway. In the confirmation choose Open Anyway rather than Move to Trash. If Terminal asks for Downloads folder access, choose Allow rather than the highlighted Don't Allow. On older macOS versions, right-click and Open can still work.

The installer:

1. Compares any existing Arc build number with the pinned build. A newer known-good Arc is used instead of the download; a newer unknown Arc stops the run with no changes. If `/Applications/Arc.app` is missing but `~/Applications/Arc.app` exists, the run stops and asks the user to move Arc to `/Applications` first, so no official Arc stays where the Dock can still open it.
2. Checks whether `StorableAuthState.json` contains a signed-in session before using the network, only to report whether the existing user id can be kept.
3. Downloads the pinned official zip, resuming an interrupted download where possible. The zip is kept at `~/Library/Application Support/Arc Alive/Arc-1.174.3-91540.zip` so reruns do not download it again.
4. Verifies the zip SHA-256, extracts it with `ditto`, verifies the pinned `Contents/MacOS/Arc` SHA-256, and verifies the complete The Browser Company signature and team ID.
5. If that download or verification fails, falls back to the user's Arc only when its version, build, executable hash and official signature exactly match a known-good release. Otherwise it stops before changing Arc.
6. Waits for Arc to quit.
7. Backs up `~/Library/Application Support/Arc` to a timestamped folder under `~/Library/Application Support/Arc Alive/Profile Backups`. The first backup, made before Arc Alive first changed anything, and the newest backup are kept; backups in between are removed. A rerun reuses the newest backup instead of making another when it is less than a day old and the profile has not changed much.
8. Builds and verifies the patched copy in a temporary folder before changing Applications.
9. Atomically exchanges it with `/Applications/Arc.app` (`renameatx_np` with `RENAME_SWAP`), so the path the Dock, default browser and Spotlight use never disappears. If the swap is refused, nothing in Applications changes.
10. Keeps the pristine original at `~/Library/Application Support/Arc Alive/Arc-original.app`. When the pinned download replaced an existing Arc, that previous app is moved to `Arc-previous <version>.app` in the same folder after the swap succeeds.
11. Grants the patched copy access to the existing "Arc Safe Storage" keychain item where possible.

Rerunning the installer reuses the saved pinned original or the verified zip instead of downloading again. Rerunning with a newer bundled engine upgrades the installation in place, rebuilding from the saved original. A package whose engine is older than the installed one stops without changes, because an older engine can discard profile data (see below). A run that was interrupted between the swap and the move leaves a bundle named `.Arc Alive new.<pid>.app` in Applications; the next installer or uninstaller run moves an original found there back to `Arc-original.app` or to the preserved previous-app copy and deletes a patched one. If an older `Arc-original.app` is still present when the pinned original is saved, it is renamed to `Arc-original saved <date>.app` rather than replaced.

`/Applications` and the home folder must be on the same volume; the installer checks this, so every move it makes is a rename.

For a no-change rehearsal, run `"Arc Alive Installer/Install Arc Alive.command" --dry-run` in Terminal. It performs the read-only checks and prints every planned action, including the download it would make; it does not download or write the cache. Add `--offline` to a real run to skip the download and use only an already verified cached zip or a known-good local Arc. `KEEPALIVE_DOWNLOAD_URL` can override the download URL for tests. The uninstaller accepts `--dry-run`.

## Uninstalling and profile data

Open `Uninstall Arc Alive.command`. It restores the untouched official Arc as `/Applications/Arc.app`. It does not delete the Arc profile or profile backups. After the restore it lists any preserved `Arc-previous` and `Arc-original saved` copies and the cached pinned Arc zip and offers to move them to the Trash; the default is to keep them.

A newer replacement engine can upgrade profile databases to a format the official engine does not read. After a newer engine has run, an older official engine (Arc 1.174.3 ships Chromium 158.0.8127.89) silently discards and recreates `Web Data`: form autocomplete entries, saved addresses and cards, and every search engine and site-search shortcut beyond the built-in list are lost. The default search engine setting, extensions, cookies, saved passwords and history survive. Restore a profile backup before opening the official engine if that data matters.

## Building a release zip

On a Mac with Xcode Command Line Tools:

```sh
make
scripts/make-release.sh
```

To include a replacement engine:

```sh
ENGINE=/path/to/ArcCore.framework scripts/make-release.sh
```

The zip is written to `dist/`. `ARC_APP=/path/to/Arc.app` can select the official Arc used for engine compatibility checks. The engine check reads the ArcCore compatibility version required by that Arc executable, so the replacement must be stamped at or above that version for the release being patched. The install path in the release package uses only base macOS tools plus the prebuilt helpers in the package. It does not use Python, clang, make, xxd, otool, lipo or nm.

`apply.sh` remains available for advanced use after `make`:

```sh
./apply.sh /Applications/Arc.app /path/to/output.app
ARCCORE=/path/to/ArcCore.framework ./apply.sh /Applications/Arc.app /path/to/output.app
```

The source app is never modified. Run it while logged in to the Mac's desktop, not over SSH, because Keychain access can ask for the login keychain password.

Requirements and consequences:

- A profile with a saved signed-in session keeps that user id, because local spaces and sidebar state can be keyed by it. A profile without one gets a stable local user id in `~/Library/Application Support/Arc Alive/local-user.json`, plus a completed-onboarding local session. Signing in before December 22, 2026 is still useful for keeping an existing account identity, but is no longer required.
- The copy uses the official app's "Arc Safe Storage" Keychain key, so saved cookies and passwords keep working and Chromium's protected settings stay valid.
- Sync, Boosts sharing, Easels, Arc Max and iCloud sidebar sync do not work. Local tabs, spaces, folders and profiles do.
- Run the copy on the Mac and user account the profile was last used on, with the same login keychain. Chromium protects security-relevant preferences with hashes encrypted by the Keychain key, plus legacy machine-bound MACs. If they do not validate it resets those preferences, which uninstalls extensions and deletes their folders.
- The copy is signed with a local self-signed certificate, without the hardened runtime.

## License

TODO: the project owner has not chosen a public license yet. Until then, the source is visible for review but all rights are reserved.

## Configuration

`~/Library/Application Support/Arc Alive/config.json` (written by `apply.sh` from `config.default.json`, which is also compiled into the dylib as the fallback). For migration, when the older `~/Library/Application Support/Arc Keep-Alive` folder exists and no new config exists, both `apply.sh` and the dylib keep using the old folder. `ARC_KEEPALIVE_CONFIG` overrides the path. Values in the file are merged over the defaults.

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
| `services.<name>.redirect` | `null`: blocked. URL: requests are rewritten to this scheme, host, port and path prefix. For `firestore` the host and port become the gRPC endpoint (`http://` turns TLS off); for `sparkle` the value is the appcast URL; for `sentry` it is the DSN. For services fetched by the engine loader (`arcContent`, `blockLists`, `arcMax`) the original path is appended, e.g. `<redirect>/web_content_behavior.json`. |

## Local Network

macOS 15 gates outgoing TCP and UDP connections to local-network addresses. The untouched Arc 1.174.3 bundle has no `NSLocalNetworkUsageDescription` and no multicast entitlement, so `apply.sh` adds a Local Network usage description before re-signing. macOS does not require the multicast entitlement on macOS, and no Bonjour service list is added because Arc does not declare one. Direct LAN addresses, such as a router or NAS page, are the cases this is meant to repair.

The patched copy has a different designated requirement from the official Arc, so macOS can treat it as a new app for this permission even if the official Arc was previously allowed. The first time Arc opens a local-network address, choose Allow if macOS asks. That first connection can fail before the answer is recorded; reload the page after allowing. If no prompt appears or the page still reports `ERR_ADDRESS_UNREACHABLE`, open System Settings > Privacy & Security > Local Network and turn on Arc. If Arc is not listed, quit Arc, open it again and load the local address once more; macOS adds an app there only after it attempts a local-network connection. Rebuilds signed with the same Arc Alive local certificate keep the same designated requirement, so the choice should survive them.

## Keychain

Chromium (`components/os_crypt/async/browser/keychain_key_provider.mm`, `components/os_crypt/common/keychain_password_mac.mm`) derives its OSCrypt key from the generic password item service "Arc Safe Storage", account "Arc" in the login keychain (the file-based keychain, through `SecItemCopyMatching` without the data-protection keychain). The key encrypts cookies and saved passwords and, since `kEncryptedPrefHashing` (`services/preferences/tracked/`), also the hashes of tracked preferences in `Secure Preferences`. When an encryptor is available and a stored encrypted hash does not decrypt to the expected value, the preference counts as changed and is reset; the legacy machine MAC is only consulted when no encrypted hash is stored (`PrefHashStoreTransactionImpl::CheckValueInternal`). So a different key, including the mock keychain's fixed `mock_password`, resets every protected preference on the first launch, and a missing item would make Chromium create a new random key with the same result.

The item's access list, as created by the official app, allows decryption only by `/Applications/Arc.app` with TBC's Developer ID requirement (team `S6N382Y83G`), and its partition list holds only `teamid:S6N382Y83G`. An ad hoc signed copy fails both: a silent read returns `errSecAuthFailed`, an interactive read makes macOS ask for the login keychain password.

`apply.sh` therefore runs `build/keychain-grant` (`helper/keychain-grant.m`), which adds the copy's designated requirement to the item's decrypt ACL and the copy's partition ID for both slices to the partition list, keeping the official app's entries, then saves the access list with the login keychain password. It prompts for that password in Terminal, and only when something has to be added. The secret itself is never read.

The partition ID is what makes rebuilds ask again. securityd assigns `teamid:<team>` only to code signed with an Apple-issued Developer ID or Development certificate; for anything else, including the local certificate, it is `cdhash:<hash>`, which changes with every rebuild that changes any signed file (a new dylib or engine). The decrypt ACL entry stays valid across such rebuilds when the copy is signed with the local certificate, but the partition list needs the new cdhash, so `apply.sh` asks for the password once per changed build. Without the grant the copy's first launch shows the macOS dialog described below.

What the user sees: one Terminal prompt `Login keychain password (to let the keep-alive copy read "Arc Safe Storage"):` during `apply.sh`, then no Keychain dialogs. If the grant was skipped or failed, the first launch shows macOS's dialog "Arc wants to use your confidential information stored in "Arc Safe Storage" in your keychain" with a password field; entering the login password and choosing **Always Allow** has the same effect. If the key cannot be read (dialog denied, item missing while a profile exists), the copy shows "Arc Alive cannot start" and quits without touching the profile.

Profiles that already ran under an earlier version of this patch (which used the mock keychain) have their protected preferences re-signed with the mock key. The first launch on the real key resets them once more, so anything reconfigured since (reinstalled extensions, search engine) is lost again; restoring `Secure Preferences` and `Extensions/` from a backup made while the official app was in use avoids that. Cookies and passwords saved under the mock key do not decrypt; those saved by the official app do again.

`apply.sh` output is deterministic, so re-applying the same build to the same Arc gives the same cdhash; `keychain-grant` then finds nothing to add and does not ask.

## Signing

`apply.sh` signs every nested binary and the app with the identity "Arc Alive Local Signing" from the login keychain (`signing-identity.sh`), and pins the app's designated requirement to that certificate:

```
identifier "company.thebrowser.Browser" and certificate leaf = H"<certificate SHA-1>"
```

Every build signed by the same certificate has this requirement, while its cdhash changes with any changed file. Signatures carry no signing time (`--signing-time=none`), so an unchanged rebuild keeps its cdhash. Apps that recognise a browser by its code signature, 1Password among them, see the same app after a rebuild; with ad hoc signing each rebuild looked like a different, unsigned app (1Password then asked for its password and reported "Chrome has an update available").

First run: if the identity does not exist, `signing-identity.sh` creates an RSA 3072 certificate (20 years, extended key usage code signing) with `/usr/bin/openssl` in a private temporary folder, imports it with its private key into the login keychain (key marked non-extractable, `codesign` on its access list) and deletes the temporary files. The private key exists only in the login keychain. Then Terminal asks `Login keychain password (to let codesign use the new signing key):`, which puts Apple's tools on the key's partition list so `codesign` can use it without a dialog. If the identity cannot be created or used, `apply.sh` signs ad hoc as before.

Prompts the owner sees:

| Run | Prompts |
|---|---|
| First run with this version | `...to let codesign use the new signing key`, then `...to let the keep-alive copy read "Arc Safe Storage"` |
| Rebuild with any changed file (new patch or engine) | `...to let the keep-alive copy read "Arc Safe Storage"` (new cdhash for the partition list, see [Keychain](#keychain)) |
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
| Firebase cannot read its Keychain group, so there is no current user and Arc discards the session; sign-ups are closed. | Before Arc reads `StorableAuthState.json`, local auth mode creates a stable local user in the Arc Alive config folder and writes a complete completed-onboarding session when none exists. Existing sessions keep their uid, have missing user fields repaired in place, and are mirrored to `local-user.json`; if the session later disappears, the same uid, name, email and avatar are restored. `-[FIRAuth getUser:error:]` and `getStoredUserForAccessGroup:error:` return a `FIRUser` decoded by Firebase's own `initWithCoder:` from an archive built from `session.user`, with a local unsigned ID token valid until 2100. User saves and stored-user removal are no-ops; token refresh (`fetchAccessTokenForcingRefresh:callback:`), auto refresh scheduling and `reloadWithCompletion:` never reach the network. The application `signOut:` action is ignored, SDK-initiated forced sign-out is ignored, sign-out and server-dependent account menu items are hidden, and account update/deletion methods fail immediately rather than hanging. | Obj-C swizzle |
| Firestore sync (and remote wipes) | Firestore settings get the redirect host, or a host under the reserved `.invalid` TLD when disabled, and every instance has its network disabled; `enableNetwork` is a no-op. `disableNetwork` alone still let the gRPC channel connect once. The `users/{uid}` document snapshot answers locally with the member name, email, avatars and creation timestamp so Arc's remote-user conversion succeeds; the stale conversion-failure marker and the cleanup feature flag are disabled. | Obj-C swizzle |
| Arc's custom app icon writes an unsealed `Icon\r` file into its own bundle, after which strict code-signature validation rejects the copy. | `-[NSWorkspace setIcon:forFile:options:]` is suppressed only for the main bundle path, and an existing empty `Icon\r` file is removed. The tradeoff is that Arc cannot change the patched copy's Finder custom icon; strict signature validity is kept instead. | Obj-C swizzle |
| LaunchDarkly could deliver `arc-force-sign-out-enabled` or the farewell dialog. | LD requests are blocked like other services, so the SDK serves its cached flags. Reads of the cache (`-[NSUserDefaults dataForKey:]` for `flags-*` keys in `com.launchdarkly.client*` suites) are rewritten so the configured overrides win, even if a bad value had been cached before. | Obj-C swizzle |
| Sparkle update checks | `startUpdater:` returns success without starting; check methods are no-ops. With a redirect, only `feedURL` is replaced (updates still need Arc's EdDSA key). | Obj-C swizzle |
| Sentry | `+[SentrySDK startWithOptions:]` / `startWithConfigureOptions:` do nothing unless a DSN redirect is set. | Obj-C swizzle |
| Firebase, LaunchDarkly, Sparkle, Sentry, Datadog, Segment HTTP traffic | An `NSURLProtocol` added to every `NSURLSession` configuration fails requests to the listed hosts with "not connected to the internet", or forwards them to the redirect. SDKs treat this as offline. | Obj-C swizzle |
| Datadog NTP (UDP) and gRPC name lookups bypass the URL system | `getaddrinfo` and `CFHostCreateWithName` are interposed; lookups of blocked hosts fail. | dyld `__interpose` |

| ArcCore's own URL loader fetches remote config (`content.arc.net`), ad-block lists (`dia-blocklists-release.diabrowser.engineering`) and favicons through Chromium's network service, a helper process the hooks above never see. | `-[ArcBrowserApplication loadUrl:withDelegate:]` and `-[ArcBrowserContext loadUrl:withDelegate:]` rewrite the configuration's URL before the engine starts the load: to the redirect, or to `blocked.keepalive.invalid`, which the resolver rules below make unresolvable. The app's delegate then gets the engine's own failure, `didFail:withError:` with -105 (`ERR_NAME_NOT_RESOLVED`), and Arc falls back to its cached and bundled copies. Other URLs pass unchanged. | Obj-C swizzle |
| Anything else the engine might send to a vendor host (redirect chains, ArcCore's Sentry tunnel for WebUI, vendor pages in tabs) | `--host-resolver-rules` maps every `engineHosts` entry of each blocked service, and `*.keepalive.invalid`, to `~NOTFOUND`. Chromium forwards the switch to its network service, so lookups fail before any DNS query leaves the machine. Redirected services are left out. | launch switch |

Only the main Arc process loads the dylib. Chromium child processes (renderers, GPU, network service) are otherwise untouched and browse normally.

### Resolver rules and ordinary browsing

The rules apply to tabs too, so they are narrower than the in-process lists. Blocked in tabs: `content.arc.net`, `resources.arc.net` (help centre), `start.arc.net`, the release hosts, `*.diabrowser.engineering` (Arc Max and block-list APIs, not Dia's website), `*.browserinternal.com`, TBC's Cloud Functions (`*-bcny-arc-server.cloudfunctions.net`), TBC's Sentry ingest host and LaunchDarkly's mobile-SDK host. Those pages and APIs are TBC's own and stop working on 2026-12-22 anyway.

Left resolvable on purpose: `arc.net` and `www.arc.net` (public web pages), and hosts shared with ordinary websites: `securetoken.googleapis.com`, `identitytoolkit.googleapis.com`, `firestore.googleapis.com`, `firebasestorage.googleapis.com` (sign-in and data for any Firebase web app), the other LaunchDarkly, Sentry, Datadog and Segment hosts (used by many sites' own scripts). Arc's SDKs for those run in the main process, where the hooks above block them; the engine was never seen contacting them. Add hosts to `engineHosts` to block them in tabs as well, at the cost of breaking sites that use those services.

