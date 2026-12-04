# Release gates

Each gate is `autorelease/gates/NN-name.sh <run>`. It exits zero only after writing `gates/NN-name.pass` (`pre` for gates 10-19, otherwise the build-id), prints one final `FAIL` line on failure, logs details under `logs/`, never publishes, and never writes to the network. A gate removes its own stale pass file before it starts. `run.sh` fetches the distribution repository before each gate batch, so gates that read `origin/main` or `origin/pages` use fresh remote state. Post-build gates check that the SHA-256 of `<run>/engine-asset.zip` equals `<run>/build-id` before they run and again before they write the pass file, and each one unpacks the asset into its own fresh work directory, which it deletes when it finishes (`ARC_GATE_KEEP_WORK=1` keeps it).

- `10-release-scope`: target and previous versions are in the target milestone, the published stable engine is in that milestone, the target is newer, and the Chromium hash is well formed. "Published" means `update/v1/stable.json` at `origin/pages` in `ARC_DIST_REPO` (`ARC_PUBLISHED_REF`), after `git ls-remote` confirms that ref is current.
- `11-xcode-pin`: `ARC_DEVELOPER_DIR` (default `/Volumes/T9/Xcode-26.3.app/Contents/Developer`) is Xcode 26.3, `xcrun` resolves the macOS SDK inside it, and its build and SDK match `XCODE_PIN` beside the release Chromium checkout and the SDK recorded in the previous official engine binary (at least one of the two must exist).
- `12-tree-hygiene`: release trees are the pipeline-owned copies, the engine worktree is clean on the milestone release upstream, no gclient repository has tracked changes outside the patch set, patched repositories have no untracked files, and every patched file equals HEAD plus all of its committed patch entries in order. Untracked Finder artifacts (`.DS_Store`, `._*`) are ignored and deleted, only inside the release engine worktree and the release Chromium checkout.
- `20-chromium-head`: after the build, the release Chromium checkout HEAD equals `target.json` `chromium_hash`, `chrome/VERSION` equals the target version, and the tree check of gate 12 passes again.
- `21-package-version`: the signed framework version, bundle version, and external-framework marker match the target version, and the ArcCore binary was built with the pinned SDK.
- `22-codesign`: the framework and every Mach-O file in it pass `codesign --verify --strict` with the requirement `certificate leaf = H"<sha1>"`, the same check the updater makes. The SHA-1 is the signer of the published stable engine, or `ARC_SIGN_CERT_SHA1`.
- `23-framework`: the engine repo `tests/check_framework.py` passes against the unpacked signed framework.
- `24-launch-smoke`: builds the ArcAlive test host against the candidate and passes the 60 second `soak_short` browser/helper/page-load smoke scenario in a VM.
- `25-safe-storage`: passes the engine stock-profile test in a VM, including readable Safe Storage protected preferences and authenticators.
- `26-session-restore`: passes the engine `restore_load` scenario in a VM.
- `30-vm-update`: installs the currently published release in a VM, serves a locally signed candidate manifest and the exact candidate asset over HTTPS from inside the VM, stages and activates the candidate with the installed updater, relaunches Arc, and verifies that it loads the activated engine.

## VM gates

Gates 24, 25, 26 and 30 never run in the `alive-lab` base image (`ARC_VM_BASE`). Each one waits until no Chromium build and no other tart VM is running, removes any leftover `arc-gate-*` clone, runs `tart clone alive-lab arc-gate-<gate>-<time>-<pid>`, boots it headless, reaches it over ssh as `ARC_VM_USER` (default `admin`) at the address from `tart ip`, and stops and deletes the clone when it exits, also on failure or SIGTERM. The base image therefore never accumulates installed builds, keychain items or test profiles, and must be shut down while gates run. Only one VM runs at a time. `ARC_VM_MEMORY_MB` lowers the clone's memory if needed. Host-test gates pass only when the copied run log shows the scenario starting and finishing, at least one passing check, and no failed check.

Gate 30 needs a persistent test CA at `/Volumes/T9/tart/alive-lab-test-ca/ca.pem` and `ca.key` (`ARC_TEST_CA_DIR`; the key must not be group or world readable), trusted for SSL in the System keychain of the `alive-lab` base image. The gate never creates or changes the CA and needs no trust change at run time: it mints a two-day ECDSA leaf for `DNS:localhost` and `IP:127.0.0.1` signed by that CA, serves the manifest and asset on `https://localhost:18443` inside the clone, and checks with `security verify-cert` that the clone trusts the leaf before it runs the updater. A missing CA fails with "test CA missing". The base image must not contain `/Applications/Arc.app` or `/Users/Shared/Arc Alive`.

## What 26-session-restore does not cover

`restore_load` is the engine-level regression test for integration report 029: in the test host, a contents restored with `restoreWebContentsWithSessionId:` starts loading by itself, commits its entry, runs script and reports `isReadyToDisplay`, with and without the host attaching its view and setting visibility. It does not reproduce the owner's blank restored tab, and a pass does not show that bug is fixed. Report 031 found that the blank tab follows the owner's long-lived browser window, and no VM run in rounds 23 to 31 has reproduced it. The gate does not cover:

- the real Arc app, its `WebContentViewController`, or the after-relaunch path where Arc creates a contents for an unloaded tab and then tells it to load;
- a window that has existed for a long time, hosted other contents, or been through display changes, sleep and wake, scale changes or an update relaunch;
- an actual first frame on screen: the test reads engine-reported state (`isLoading`, title, `isReadyToDisplay`, script results), not pixels, hit testing or a DevTools target;
- network loads: the restored page is a local file.

`30-vm-update` relaunches the real Arc after the update but only checks that it stays up for 20 seconds on the activated engine; it does not restore or inspect tabs.
