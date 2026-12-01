# Release gates

Each gate is `autorelease/gates/NN-name.sh <run>`. It exits zero only after writing `gates/NN-name.pass`, prints one final `FAIL` line on failure, logs details under `logs/`, never publishes, and never writes to the network. Post-build gates verify that the SHA-256 of `<run>/engine-asset.zip` equals `<run>/build-id` before unpacking it in the run directory.

- `10-release-scope`: target and previous versions are in the target milestone, the published stable engine is in that milestone, the target is newer, and the Chromium hash is well formed.
- `11-xcode-pin`: `ARC_DEVELOPER_DIR` is Xcode 26.3 and its SDK version matches the SDK recorded in the previous official engine binary.
- `12-tree-hygiene`: release trees are the pipeline-owned copies, the engine worktree is clean on the milestone release upstream, and Chromium content equals HEAD plus exactly the committed patch set.
- `20-chromium-head`: after sync, the release Chromium checkout HEAD equals `target.json` `chromium_hash` and `chrome/VERSION` equals the target version.
- `21-package-version`: the signed framework version, bundle version, and external-framework marker match the target version.
- `22-codesign`: `codesign --verify --deep --strict` passes and every Mach-O file is signed by `ARC_SIGN_IDENTITY`.
- `23-framework`: the engine repo `tests/check_framework.py` passes against the unpacked signed framework.
- `24-launch-smoke`: builds the ArcAlive test host against the candidate, copies a fixture profile, and passes the 60 second `soak_short` browser/helper/page-load smoke scenario in `alive-lab`.
- `25-safe-storage`: passes the engine stock-profile test in `alive-lab`, including readable Safe Storage protected preferences and authenticators.
- `26-session-restore`: passes the engine `restore_load` scenario in `alive-lab`, proving restored contents load, commit, run script, and become ready to display.
- `30-vm-update`: installs the currently published release in `alive-lab`, serves a locally signed candidate manifest and asset over trusted localhost HTTPS, stages and activates the candidate, relaunches Arc, and verifies that it loads the activated engine.

`30-vm-update` is an end-to-end updater/probation smoke check, not a pixel-perfect reproduction of the owner's blank restored-tab report. Integration report 031 says that symptom follows the owner's existing window and is not reliably reproducible in the VM, so `26-session-restore` is the deterministic proxy for restored contents that never commit.
