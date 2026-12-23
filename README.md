# Arc Alive

Keeps Arc running as a normal signed-in browser after The Browser Company's account services shut down on December 22, 2026. The installer downloads the official Arc 1.174.3 from releases.arc.net, verifies it and patches it locally; no Arc code or assets are distributed here.

Not affiliated with or endorsed by The Browser Company.

## Install

Quit Arc, open Terminal and paste:

```sh
curl -fsSL https://arc.axu.dev/install | bash
```

Press Return when asked and type your Mac password if asked (typing is hidden). Prefer not to pipe into bash, or want the zip? See [other ways to install](docs/internals.md#the-one-line-install-script).

**Update:** Arc Alive updates itself through Arc's own Check for Updates. Running the install command again also works, except on a copy set up from Arc 1.175.0 or 1.176.1, where it stops without changing anything.

**Uninstall:** download `Arc-Alive-Installer.zip` from the [latest release](https://github.com/AdamEXu/arc-alive/releases/latest), unzip it and open `Uninstall Arc Alive.command`. It restores the official Arc and keeps your profile.

## Things to keep in mind

- **Apple silicon Macs only.** The installer stops on an Intel Mac.
- **No sign-in needed.** A signed-in profile keeps its user; without one Arc Alive creates a stable local user.
- **What stops working:** Sync, Boosts sharing, Easels, Arc Max and iCloud sidebar sync. Local tabs, spaces, folders and profiles keep working.
- **Newer Arc versions:** new installs use Arc 1.174.3. An untouched official Arc 1.175.0 or 1.176.1 already on your Mac is kept at its version and patched. Any other newer official Arc is replaced by Arc 1.174.3 and goes to the Trash. A modified Arc, or one whose Chromium engine is newer than Arc Alive's, stops the install without changing anything.
- **Same Mac, same user account.** Run it where the profile was last used, with the same login keychain. Otherwise Chromium resets protected settings, which uninstalls extensions.
- **Password prompts are expected.** The installer asks for your Mac password so Arc keeps your saved logins and the patched copy can be signed locally. If Arc asks about "Arc Safe Storage" on first launch, enter the password and choose Always Allow.
- **What it changes:** `/Applications/Arc.app` is swapped for a patched, locally signed copy (same Dock icon and default browser). The previous Arc goes to the Trash. No second copy of Arc is kept, and Arc Alive keeps its files in `/Users/Shared/Arc Alive`: never delete that folder by hand, use the uninstaller.
- **Uninstalling after a newer engine loses some data.** Going back to the official engine discards form autofill entries, saved addresses and cards, and custom search engines. Cookies, passwords, history and extensions survive. The uninstaller keeps any profile backups in `~/Library/Application Support/Arc Alive/Profile Backups`; restore one before opening the official Arc if that data matters.
- **Coming from Dia?** If Dia is installed, the installer offers to bring its tabs and logins over. This replaces your Arc data; the default is No.
- **Needs about 3.5 GB free**, and `/Applications` and your home folder on the same disk.
- **"Operation not permitted":** turn on Terminal under System Settings > Privacy & Security > App Management, then run the installer again. The installer opens that page for you.
- **If an install was interrupted** (window closed, Mac turned off), run the installer again. It cleans up the leftover state.
- **Local network pages** (router, NAS): choose Allow when macOS asks, then reload. If needed, turn on Arc in System Settings > Privacy & Security > Local Network.
- **Logs** are in `~/Library/Logs/Arc Alive`.

## Building

Needs the Xcode Command Line Tools (clang and Swift).

```sh
make
scripts/test-quick.sh
```

Building the installer zip, configuration, keychain and signing details, the hooks and `apply.sh`: [docs/internals.md](docs/internals.md).

## License

MIT, see [LICENSE](LICENSE). Third-party notices are in [NOTICE](NOTICE).
