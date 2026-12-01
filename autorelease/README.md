# Arc Alive autorelease operator guide

This directory is the autonomous same-milestone Chromium point-release pipeline for Side B. It polls Chrome Stable for Mac every five minutes, rebuilds the pipeline-owned release engine tree, runs the required gates, publishes without approval when every gate passes, and sends ntfy alerts when human attention is needed.

## Install on Side B

Run from the Side B clone of this repository:

```sh
autorelease/install-sideb.sh
```

The installer creates `~/.arc-autorelease`, copies `config.example.env` to `config.env` only when missing, renders and loads the two launchd jobs, then prints a self-check. Edit `~/.arc-autorelease/config.env` before rerunning the installer if any path differs. Put the long-lived Claude OAuth token in `~/.arc-autorelease/claude-token` with mode 600, either as the raw token or as `CLAUDE_CODE_OAUTH_TOKEN=...`.

Do not run the installer on a laptop or the owner build Mac. It loads persistent jobs only when run without `--no-load`.

## Normal operation

`poll.sh` reads Chrome Stable from chromiumdash and the live engine from `https://arc.axu.dev/update/v1/stable.json`. A same-milestone newer point release is recorded in `~/.arc-autorelease/state/pending-target.json`. If the T9 release checkout is present and no run lock is active, the poll launches:

```sh
/usr/bin/caffeinate -i autorelease/run.sh <chromium-version>
```

A different milestone never builds automatically. It sends one high-priority notification per day. Network failures are quiet until six consecutive failures, then notify at most once per day. The poll also refreshes the GitHub heartbeat variable at most every 30 minutes and checks Claude authentication once per day.

`run.sh` is resumable. Its run directory is `~/.arc-autorelease/state/runs/<chromium-version>/` with `target.json`, `state`, `failure.txt`, `logs/` and `gates/`. The order is pre-build gates, `scripts/update_chromium.sh <version> --official`, packaging, post-build gates, publish, then the engine-branch commit, push and tag. When Chrome supersedes an unfinished older target, the runner adds `--restart` only for that target change; ordinary retries resume the existing engine update state. Gate pass files are deleted before every gate batch and after any fixer-agent attempt, so the agent cannot forge them.

A failed run records `retry_after` two hours later and sends a high-priority notification with the step and log tail. The next poll after that time resumes the same run directory. State is never reset automatically after a failure.

## Manual inspection

```sh
autorelease/poll.sh --dry-run
autorelease/run.sh --dry-run 159.0.8154.35
cat ~/.arc-autorelease/state/last-check.json
cat ~/.arc-autorelease/state/runs/<version>/state
tail -100 ~/.arc-autorelease/state/runs/<version>/logs/run.log
```

Dry runs print decisions and commands without writing state, building, publishing, sending notifications or updating the heartbeat.

For local tests, `poll.sh` accepts fake input files through `ARC_RELEASES_JSON_FILE` and `ARC_LIVE_JSON_FILE`. Point `ARC_STATE_DIR` at a temporary directory and set `ARC_SKIP_HEARTBEAT=1` and `ARC_SKIP_TOKEN_CHECK=1`.

## Recovery

Do not delete a run directory unless the target is abandoned. To retry immediately, remove only the `retry_after` line from the run's `state` file or wait for it to expire, then run `autorelease/run.sh <version>`. The engine update script has its own resumable state under the release engine worktree.

If the fixer agent cannot rebase a patch twice, inspect `logs/fixer-1.log`, `logs/fixer-2.log` and any `fixer-N-failure.md` in the run directory. Fix the release worktree manually, then rerun `autorelease/run.sh <version>`.

The pipeline-owned trees are `/Volumes/T9/projects/arc-alive-release` and `/Volumes/T9/chromium-release/src`. The owner's live trees `/Volumes/T9/projects/arc-alive` and `/Volumes/T9/chromium/src` are never valid pipeline inputs or outputs.
