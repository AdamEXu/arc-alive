# Cloudflare Pages setup

This is the one-time owner setup for the public update host. Do not use `wrangler pages project create`: that creates a Direct Upload project, and a Direct Upload project cannot later be converted to Git integration. The project must be Git-connected because CI publishes the `pages` branch and Cloudflare deploys that branch.

The `pages` branch is not a branch of the whole repository. CI creates each of its commits with a root tree exactly equal to the committed `docs/` directory from `main`. Therefore the Pages build output is the repository root of the `pages` branch.

## 1. Install and authenticate the CLI

Use the current `cf` 1.0 release candidate:

```sh
npm install -g cf@1.0.0-rc.6
cf auth login
```

If this Cloudflare account has never been connected to GitHub, first open the Cloudflare dashboard, go to Workers and Pages, choose Create application, Pages, Connect to GitHub, and grant access to `AdamEXu/arc-alive`. That authorization is account-level and only has to be done once.

## 2. Create the Git-connected project

Run this setup after the first successful publication workflow has created the `pages` branch. Creating the project earlier is not useful because Cloudflare has no production branch to deploy yet.

Run these commands from any directory after authentication:

```sh
REPO_ID="$(gh repo view AdamEXu/arc-alive --json databaseId --jq .databaseId)"
OWNER_ID="$(gh api users/AdamEXu --jq .id)"

cf pages create \
  --name arc-alive \
  --production-branch pages \
  --build-config-build-command "exit 0" \
  --build-config-destination-dir "/" \
  --build-config-root-dir "/" \
  --build-config-build-caching=false \
  --source-type github \
  --source-config-owner AdamEXu \
  --source-config-owner-id "$OWNER_ID" \
  --source-config-repo-name arc-alive \
  --source-config-repo-id "$REPO_ID" \
  --source-config-production-branch pages \
  --source-config-production-deployments-enabled=true \
  --source-config-preview-deployment-setting none \
  --source-config-pr-comments-enabled=false
```

The resulting public Pages hostname is `arc-alive.pages.dev`. There is no build: `exit 0` succeeds, and `/` is the output directory because the branch root already is the deployable static tree.

## 3. Attach the custom domain

```sh
cf pages domains create arc-alive --name arc.axu.dev
```

If `axu.dev` is in the same Cloudflare account, Pages may create the DNS record automatically. Check the zone before creating it yourself. If the record is absent, run:

```sh
cf dns records create --zone axu.dev --body '{"type":"CNAME","name":"arc","content":"arc-alive.pages.dev","proxied":true,"ttl":1}'
```

If `axu.dev` is not in the same Cloudflare account, create the same CNAME at the DNS provider for `axu.dev`, then retry validation if needed:

```sh
cf pages domains validation retry arc.axu.dev --project-name arc-alive
```

## 4. Cache headers

`docs/_headers` is copied to the root of the `pages` branch, so Cloudflare Pages reads it as `/_headers`. It sets:

- `/update/v1/*`: `Cache-Control: public, max-age=30, must-revalidate, no-transform`
- `/release-notes/*`: `Cache-Control: public, max-age=86400, stale-while-revalidate=604800, no-transform`
- `/install`: `Content-Type: text/plain; charset=utf-8`, `Cache-Control: public, max-age=300, must-revalidate, no-transform` and `X-Content-Type-Options: nosniff`, so the one-line install script (`curl -fsSL https://arc.axu.dev/install | bash`) shows as text in a browser and a new installer release reaches new users within minutes

`docs/functions/install.js` is a Pages Function on `/install`: a request whose `Accept` contains `text/html` (a browser) gets a short HTML page with the copyable install command, and every other request gets the unchanged static script. Both responses carry `Vary: Accept`.

The short manifest lifetime keeps rollout and hold changes prompt. `no-transform` prevents content transformation of signed metadata. Release notes are immutable for a release ID, so they can be cached longer.

## 5. What CI publishes

On every `main` push that changes `docs/update/**`, `docs/release-notes/**`, `docs/install`, `docs/_headers` or `docs/functions/**`, `.github/workflows/publish-pages.yml`:

1. Verifies every channel envelope with the same verifier used by clients.
2. Refuses to publish while production trust anchors are empty.
3. Checks serial, build, target and delegation monotonicity against the current `pages` tip.
4. Checks release notes byte equality with signed `notes_html`.
5. Checks every GitHub Release asset URL with HEAD and checks hashes under the documented sampling rule in `scripts/verify-docs.py`.
6. Checks `docs/install`: it must pass `bash -n`, be exactly the output of `scripts/make-install-script.sh` for the installer release it names, and that release's `Arc-Alive-Installer.zip` must match its size and SHA-256 (HEAD and full download). It affects only new installs: installed copies never read it.
7. Creates a new `pages` commit whose tree is exactly `docs/` and pushes it without force using only `GITHUB_TOKEN`.

Do not commit directly to `pages`.
