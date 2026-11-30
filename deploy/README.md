# Deploying shortlink

Live at **https://afhs.my.id** (redirects) and **https://app.afhs.my.id** (UI + `/api/*`), on the
shared afh-infra VPS.

**Releases go through CI/CD only.** Push to `main` and `.github/workflows/ci-cd.yml` runs:

```
test-api (go vet · go test against Postgres 16) ┐
test-web (npm ci · typecheck)                   ┴→ images → deploy → smoke test
```

Pull requests run the tests only. Never build on the VPS (a Next build peaks at 1–1.5 GB, PRD CD-01),
and never ship images or compose files to it by hand.

| Piece | Where |
|---|---|
| Images | `ghcr.io/azizhudaya/shortlink-api:<tree hash of api/>`, `…/shortlink-web:<tree hash of web/>` |
| Server side | `/srv/shortlink/`: `docker-compose.yml` (written by each deploy) and `.env` (secrets + `API_TAG`/`WEB_TAG`) |
| Routes | `afh-infra/caddy/Caddyfile` |
| Registry | `afh-infra/docs/NETWORKS.md` |

## Content-addressed tags

Each image is tagged with the git tree hash of its directory (`git rev-parse HEAD:api`). The same
code always gets the same tag, so:

- a commit that only touches `web/` leaves `API_TAG` unchanged, and the API container (the redirect
  path) is **not restarted**; the same goes the other way round;
- an image whose tree is already in GHCR is not rebuilt;
- a deploy that failed is retried in full by the next push, since tags don't depend on what changed.

## How the deploy step works

The pipeline connects with an SSH key that the VPS pins to one script, `/srv/shortlink/vps-deploy.sh`
(source: `deploy/vps-deploy.sh`), via `command="…",restrict` in `authorized_keys`. That key can't open
a shell, forward ports or run anything else. The script:

1. accepts only two 40-character hex tags;
2. validates the incoming `docker-compose.yml` with the new tags before touching anything live;
3. rewrites only the `API_TAG`/`WEB_TAG` lines of `.env`. The secrets are never sent or replaced;
4. logs in to GHCR with the job's short-lived `GITHUB_TOKEN` (logged out on exit), pulls both images;
5. rolls out the API first and waits for its `/healthz` (which pings Postgres) through the Caddy
   container, then the web container;
6. on failure, restores the previous compose file and `.env`, and restarts the old release.

Migrations are embedded in the API and run when it starts (`migrations.Up`), so a deploy needs no
separate migration step. Keep migrations backward-compatible with the previous release: if the
rollout fails after the new API migrated, the old API runs against the new schema.

**Rollback:** revert the bad commit on `main` and push.

## One-time setup (done by the owner)

Until these are in place, the `deploy` job is skipped and CI only tests and publishes images.

1. **Key pair for CI**, on your machine: `ssh-keygen -t ed25519 -N '' -C shortlink-ci -f shortlink-ci`
2. **On the VPS:**
   - `/srv/shortlink` holds only `.env` (mode 0600) and the files the deploy writes. The source
     checkout that used to live there is no longer needed.
   - Install `deploy/vps-deploy.sh` as `/srv/shortlink/vps-deploy.sh` (root-owned, `chmod 755`).
   - Add to `~ubuntu/.ssh/authorized_keys`:
     `command="/srv/shortlink/vps-deploy.sh",restrict <contents of shortlink-ci.pub>`
3. **GitHub → shortlink → Settings:**
   - Environments: create `production`.
   - Secrets: `VPS_HOST`, `VPS_USER` = `ubuntu`, `VPS_SSH_KEY` = contents of `shortlink-ci`,
     `VPS_KNOWN_HOSTS` = output of `ssh-keyscan -t ed25519 <host>`.
   - Variables: `DEPLOY_ENABLED` = `true`; optionally `SMOKE_SHORT_CODE` = a code that must keep
     returning 302.
4. Delete the local `shortlink-ci` private key, then re-run the latest `ci-cd` workflow on `main`.

When `deploy/vps-deploy.sh` changes, reinstall it on the VPS.
