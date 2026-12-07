# Arc Alive autorelease operator guide

This directory is the autonomous same-milestone Chromium point-release pipeline for Side B. It polls Chrome Stable for Mac every five minutes, rebuilds the pipeline-owned release engine tree, runs the required gates, publishes without approval when every gate passes, and sends ntfy alerts when human attention is needed.

## Install on Side B

Run from the Side B clone of this repository, checked out on `main` (publish.sh only publishes from `main`):

```sh
autorelease/install-sideb.sh
```

The installer creates `~/.arc-autorelease`, copies `config.example.env` to `config.env` only when missing, fills `~/.arc-autorelease/arc-binaries` with the SHA-256-pinned Arc binaries listed in `known-releases.txt` from `/Volumes/T9/arc-archive/releases` (`ARC_ARC_ARCHIVE`), renders and loads the two launchd jobs, then prints a self-check. Values in `config.env` are defaults: an environment variable of the same name overrides them. If `ARC_NTFY_TOPIC` is unset it is read from `~/.arc-autorelease/ntfy-topic`. Put the long-lived Claude OAuth token from `claude setup-token` in `~/.arc-autorelease/claude-token` with mode 600, either as the raw token or as `CLAUDE_CODE_OAUTH_TOKEN=...`. It is passed only to the claude command itself, never exported to `run.sh`, the build or the gates.

Do not run the installer on a laptop or the owner build Mac. It loads persistent jobs only when run without `--no-load`, and it renders plists into `~/Library/LaunchAgents` even with `--no-load`.

Release trees and toolchain:

- Release engine clone `/Volumes/T9/projects/arc-alive-release`, a standalone clone of `github.com/AdamEXu/arc-alive-engine` (not a worktree of the owner's clone), on branch `release-159` with upstream `origin/chromium-159-stable`. Its ignored `scripts/env.local.sh` points at `/Volumes/T9/chromium-release/src`. Autoreleases land on `origin/chromium-<milestone>-stable` like any other release, so the owner rebases local work onto it before pushing. After a manual milestone update, point the clone at the new milestone with `git checkout -b release-<milestone> --track origin/chromium-<milestone>-stable`; the `12-tree-hygiene` gate refuses any other upstream.
- Pipeline commits in the release clone are unsigned. Its `.git/config` asks for SSH commit signing with the owner's `~/.ssh/id_ed25519.pub`, but Side B has no such key, so `run.sh` overrides `commit.gpgsign=false` for its own commits and rebases and for every child process, and the fixer brief tells the agent to commit with `git -c commit.gpgsign=false commit`. The installer self-check makes a real commit under the release clone's git config with that override and reports whether signing would have worked.
- Builds use `ARC_DEVELOPER_DIR=/Volumes/T9/Xcode-26.3.app/Contents/Developer`.
- The owner's live trees `/Volumes/T9/projects/arc-alive` and `/Volumes/T9/chromium/src` are never touched. `run.sh` refuses to start when a configured release tree resolves to, contains or sits inside an owner tree, or when the engine origin is not `github.com/AdamEXu/arc-alive-engine`.

## Normal operation

`poll.sh` reads Chrome Stable from chromiumdash and the live engine from `https://arc.axu.dev/update/v1/stable.json`. A same-milestone newer point release is recorded in `~/.arc-autorelease/state/pending-target.json`. If the T9 release checkout is present, there is enough disk (100 GB free on T9 and 20 GB on the system disk) and no run lock is active, the poll launches `autorelease/run.sh <chromium-version>` in its own process group. The run holds a `caffeinate -i` assertion while it lives.

A different milestone never builds automatically. It sends one high-priority notification per day. Network failures are quiet until six consecutive failures, then notify at most once per day.

Every poll that completes, whatever it decided (T9 absent, run in progress, nothing to do, network down), refreshes the `AUTORELEASE_HEARTBEAT` repository variable at most every 30 minutes, so a four-hour build never looks like a dead machine. A poll that crashes withholds the heartbeat and notifies at most every six hours. Once per day the poll also:

- runs one tiny unattended `claude -p` call with exactly the fixer's model alias, effort and flags, and notifies `urgent` if it fails (expired token, CLI flag change, model alias change);
- checks the GitHub `autorelease-watchdog.yml` workflow: re-enables it if disabled, and notifies `high` if it is missing, its last run is older than six hours or its last run failed;
- checks the stable uBlock Origin releases on `github.com/gorhill/uBlock`, skipping drafts, prereleases and non-stable version tags. When the newest release with a `uBlock0_<version>.chromium.zip` asset is newer than the pin in the release engine, it records `state/pending-ublock.json` with the SHA-256 digest GitHub publishes for that zip. A release without a digest is not recorded. A failed check retries hourly and notifies after three failures in a row.

A pending uBlock Origin update rides along with the next Chromium point-release run. If Chromium is already current, the poll starts a content run for the same Chromium version. That run applies the pin with the engine's `scripts/fetch_bundled_extensions.py --pin`, checks that the downloaded zip matches the recorded GitHub digest and that its embedded manifest version matches, rebuilds with `--force` on its first build attempt, and then uses the same commit, package, gates, publish and engine-push path as a Chromium update. Content runs live in `state/runs/<chromium>-ublock-<ubo-version>/`, so they cannot be mistaken for the Chromium run for the same version. A uBO download or verification failure does not block a Chromium security run; it stays pending for the later content run. No content run starts while a published run still waits to push its engine commits, and a content run whose release tree already pins the requested version stops as superseded without building or publishing.

The poll also notifies `high` when a pending target waits more than 30 minutes for the T9 SSD (repeated every 12 hours), when disk space blocks a build (every 6 hours), when a finished run is still not live after 3 hours, when `run.sh` repeatedly exits before taking its lock, and once whenever Side B switches to battery power.

## Run steps

`run.sh` is resumable. Its run directory is `~/.arc-autorelease/state/runs/<chromium-version>/` with `target.json`, `state`, `failure.txt`, `logs/` and `gates/`. The steps are:

1. `engine_sync`: fetch `origin/chromium-<milestone>-stable`; when the release clone is clean and no engine update is in progress, fast-forward or rebase onto it so owner pushes are built.
2. Pre-build gates (`gates/1?-*.sh`). When the release trees hold an unfinished update for a superseded target, these are deferred until after the build.
3. `scripts/update_chromium.sh <version> --official`, with a 12-hour bound. Exit 1 is retried once. Exit 1, 3 or 4 then starts the Claude fixer (`--model opus`, effort `medium`, then `high`, `--permission-mode bypassPermissions`, `--permission-prompts none`, stdin closed, 4-hour bound) and reruns the update. Each run invocation may use two fixer attempts, each target at most six in total; after that the failure is `urgent`. A stale `arc-alive-build.lock` left by a killed build is removed when no build process is running. The fixer runs as a T3 Code thread (`t3 thread start --provider claudeAgent --model claude-opus-5-5 --wait --json` in the release tree, `ARC_T3_BIN`, default `~/.t3/bin/t3`) so it can be watched and joined in the T3 Code app, with a preamble that overrides any global instructions (such as `~/.claude/CLAUDE.md`) about delegation, subagents, workflows, approvals and commit or push policy, and forbids subagents, delegation, scheduling and questions. CLI-started `claudeAgent` threads run in T3's `full-access` runtime mode; a fixer thread found in any other mode sends a `high` alert. A thread that stops to ask a question sends a `high` alert. The T3 CLI cannot stop a thread, so when a thread outlives the 4-hour bound the run polls `t3 thread show` for up to 20 minutes (`ARC_T3_IDLE_GRACE`) until it is idle before rerunning the update. If it is still busy, the build step fails `high` (exit 125) without rerunning the update or starting another fixer; stop the thread in the app. Every build step also starts by waiting, within the same grace period, for any open `Arc Alive fixer:` thread in the release tree, which covers threads left behind by an interrupted run. When the CLI is missing, the T3 server is not running (it lives inside the T3 Code desktop app) or the CLI fails before creating a thread, the fixer runs through `claude -p` as above and sends a `low` note at most once a day. The installer registers the release tree as a T3 project when T3 is available and reports T3 reachability as a warning only.
4. `engine_commit`: commit tracked release-clone changes as `Target Chromium <version>`, then rerun the pre-build gates against the committed tree. This catches a fixer that left unexported or uncommitted changes.
5. `package-engine.sh`, then the post-build gates (`gates/[2-9]?-*.sh`). Every gate listed in `gates/REQUIRED` must exist and be executable. Packaging fetches the distribution repository and computes engine, release, build and manifest serials from `origin/main`, never from possibly unpushed working-tree state.
6. `publish.sh`. Before packaging and before publishing, the run stops as `superseded` (default-priority notification, no publish) if the live stable engine is already at or past the target, for example after a manual release from another checkout. `publish.sh` exits 2 when gate evidence does not cover the build, exits 5 when an immutable GitHub release or manifest has burned the engine serial or asset, and exits 6 while an owner rollback directive is active in either channel. Any other nonzero exit is an ordinary `high` failure. Exit 5 makes `run.sh` delete the package artifacts, repackage with a fresh serial and rerun the post-build gates, at most twice per target before failing `high`. Exit 6 fails `urgent` as `publishing paused by active rollback; Chrome <version> not shipped` on every retry. When the published beta and stable manifests use different runtimes, the engine update ships on stable only, beta stays unchanged, the publish commit is titled `Publish Arc Alive <id> on stable`, and the run sends a `high` alert saying beta was skipped and why. Matching runtimes publish both channels as before.
7. `engine_push`: fetch, rebase onto `origin/chromium-<milestone>-stable` if the owner pushed meanwhile, and push `HEAD` to it without force, retrying up to three times on a rejected push. A rebase conflict stops the run with a notification and leaves the clone at its previous commit. A run that published but failed or died before this step is relaunched by the poll once its `retry_after` passes, even though the live manifest is already current; it resumes at `engine_push` and sends the published notification when it finishes.

Gate pass files are deleted before every gate batch and after every fixer attempt, so the agent cannot forge them. Gates never run concurrently with the pipeline's own build because the steps are sequential, and the VM gates wait for any other ninja or siso build on the machine.

A failed step records `retry_after` two hours later (30 minutes for low disk) and sends a notification with the step and log tail. The next poll after that time resumes the same run directory. If the T9 SSD disappears during a run, the failure is recorded as a pause that resumes as soon as T9 is mounted again. SIGTERM, SIGINT and SIGHUP stop the child processes and resume on the next poll. If the run is killed outright (`kill -9`, crash, power loss), the next poll finds the dead lock, stops any processes left in the run's process group, clears the lock, notifies and resumes from the last completed step.

## Sleep, reboot and FileVault

The `awake` job keeps `caffeinate -s` running, which prevents system sleep only on AC power. On battery Side B can sleep and the pipeline stalls; the poll notifies once when it sees battery power. Closing a laptop lid without an external display can still force sleep.

Both launchd jobs are LaunchAgents with `RunAtLoad`, so they start again when the user logs in after a reboot. FileVault is on, so after a reboot nothing runs until someone logs in at the FileVault prompt: no polls, no heartbeat, no notifications from Side B. The GitHub `autorelease-watchdog` workflow covers that gap: it alerts when the heartbeat is more than three hours old and when Arc Alive falls behind Chrome Stable. A same-milestone lag alerts `high` after 12 hours and `urgent` after 48; a new milestone alerts `high` daily and `urgent` every two hours once it is 48 hours old. It posts to the `NTFY_TOPIC` repository secret, which must be the same topic as Side B's `ARC_NTFY_TOPIC`, and a final `if: failure()` step sends an `urgent` alert when the watchdog job itself fails.

## Manual inspection

```sh
autorelease/poll.sh --dry-run
autorelease/run.sh --dry-run 159.0.8154.35
cat ~/.arc-autorelease/state/last-check.json
cat ~/.arc-autorelease/state/runs/<version>/state
tail -100 ~/.arc-autorelease/state/runs/<version>/logs/run.log
```

Dry runs print decisions and commands without writing state, building, publishing, sending notifications or updating the heartbeat.

For local tests, `poll.sh` accepts fake input files through `ARC_RELEASES_JSON_FILE` and `ARC_LIVE_JSON_FILE`. `autorelease/tests/orchestrator/test-orchestrator.sh` runs the sandbox suite with a fake engine repo, bare remote, gates, packager, publisher and claude; it never touches launchd or the network. `autorelease/tests/e2e/test-e2e.sh` runs the real `poll.sh`, `run.sh`, `package-engine.sh`, gate library, release-scope gate and `publish.sh` end to end in a sandbox, with GitHub, ntfy, claude, codesign, the Chromium build and the VM gates stubbed. It covers a milestone bump, an unmounted T9, a failed gate and a successful publish, and signs sandbox manifests with the keys in `~/.arc-alive-release`.

## Recovery

Do not delete a run directory unless the target is abandoned. To retry immediately, remove only the `retry_after` line from the run's `state` file or wait for it to expire, then run `autorelease/run.sh <version>`. The engine update script has its own resumable state under the release engine clone. To give the fixer a fresh budget, remove the `fixer_attempts` line.

If the fixer cannot rebase a patch, inspect `logs/fixer-N.log` and any `fixer-N-failure.md` in the run directory. Fix the release clone manually, commit there with `git -c commit.gpgsign=false commit` on Side B, then rerun `autorelease/run.sh <version>`.
