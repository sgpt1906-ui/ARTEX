# ARTEX supervised deployment (Docker on your host, driven by GitHub Actions)

Short version of the design decision, then the runbook.

## Why not "everything on GitHub Actions"

GitHub Actions hosted runners cannot host the running installation. That is a
rules limit and a technical one:

- The Actions terms only allow hosted runners for work "related to the
  production, testing, deployment, or publication of the software project", and
  forbid use "as part of a serverless application" or "as a remote desktop".
  Serving an interactive console to your tablet from a runner is that excluded
  pattern.
- A hosted job is capped at 6 hours (a self-hosted runner at 5 days). Retaining a
  session by relaunching a job when it ends is limit evasion, which is exactly
  what we are not doing.
- Runners have no inbound networking and a fresh disk per job, so there is
  nothing to reach and nothing to keep.

What Actions *is* used for, which the terms allow: building and publishing the
images (`artex-images.yml`), one manual deploy+verify run (`artex-deploy.yml`),
and the nightly encrypted backup (`artex-backup.yml`). The stack itself runs on
your host, reached over HTTPS. Same single GitHub Actions-driven workflow, no
standing runner cost, and no policy breach.

## What gets deployed

Everything the pinned revision requires, with upstream's isolation intact:

| Service | Image | Role |
| --- | --- | --- |
| `artex` | `artex@sha256:…` | panel: API, UI, SSE; holds DB creds and keys; **no** docker socket |
| `postgres` | `postgres:16-alpine@sha256:…` | database (volume `pgdata`) |
| `artex-runner` | `artex-runner@sha256:…` | **only** service with `/var/run/docker.sock`; `:8789` on internal `runner-net`; bearer token |
| `artex-worker` | `artex-worker@sha256:…` | per-task: read-only rootfs, `cap_drop ALL`, uid 10001, pids/mem/cpu capped |
| `artex-egress-proxy` | `artex-egress-proxy@sha256:…` | per-task allowlist proxy (HTTP CONNECT + SOCKS5), DNS pinning, audit log |
| `caddy` | built from `deploy/caddy` | TLS front, SSE-safe, DNS-01 certificates |
| `backup` (one-shot) | `artex-backup@sha256:…` | age-encrypted archive + rclone upload |

`ARTEX_SANDBOX=required` is pinned in `compose.prod.yml`; the preflight fails if
the merged config stops requiring it, if `docker.sock` appears anywhere but the
runner, or if the panel publishes a port.

## Files

| File | Purpose |
| --- | --- |
| `PLAN.md` | feasibility, architecture, staged plan, acceptance checklist |
| `pins.env` | revision + image digests + helper versions |
| `SECRETS.md` | every secret, where it goes, what to do if it leaks |
| `compose.prod.yml` | overlay on the pinned upstream compose file |
| `caddy/` | Caddyfile template + image (DuckDNS DNS-01, docker-proxy resolver) |
| `01-provision.sh` … `06-verify.sh` | the six deploy stages, each idempotent |
| `preflight.sh` | checks that must pass before anything runs |
| `scripts/backup.sh`, `scripts/restore.sh` | run inside the backup image |
| `backup-run.sh`, `restore-run.sh` | host wrappers for those |
| `rehearse.sh` | restore rehearsal into a throwaway project |
| `backup.Dockerfile` | the backup/restore image |

## Runbook

### 0. One-time, on your side

1. **Host**: a Linux VM you can SSH to with sudo. 1 vCPU / 1 GB works (builds
   happen elsewhere) but 2 GB is comfortable; 40 GB disk.
2. **Name + HTTPS**: a DuckDNS subdomain and its token (route `caddy`), or a
   domain on Cloudflare and a tunnel token (route `tunnel`).
3. **Secrets**: follow `SECRETS.md` §1–§3 and add them under
   *Settings → Secrets and variables → Actions*.
4. **Images**: run **artex-images** once, copy the five digest lines into the
   repository variables, and update `pins.env`.

### 1. Build images

Actions → **artex-images** → *Run workflow*, `revision` left at the pinned
`8d05b6a…`, `platforms` = `linux/amd64` unless the host is ARM.

Expect ~40–70 minutes: the panel image compiles the Next.js frontend and ships
recon tooling (~6 GB uncompressed). The workflow records each digest in the run
summary; those digests are the only thing the deploy step trusts.

> The first build may fail on a runner if the panel image plus the push exceeds
> the runner's disk. The log will say so; the fix is `platforms: linux/amd64`
> (already the default) and not building all four concurrently.

### 2. Deploy

Actions → **artex-deploy** → *Run workflow*, `confirm` = `deploy`. The six stages
print a PASS/FAIL line each:

1. provision (Docker, swap, `/srv/artex`, kernel checks)
2. install (pinned compose, `.env` mode 600, pull digests)
3. configure (secrets to the host, readiness table)
4. start (postgres → runner healthy → panel healthy → first-run claim)
5. expose (HTTPS route)
6. verify (DNS, TLS, health, login, authenticated API, SSE bytes, HTTP redirect)

### 3. Sign in on the tablet

Open `https://<ARTEX_DOMAIN>`. The console password is on the host:

```bash
sudo cat /srv/artex/bootstrap/admin-password.txt
```

Then **reload twice and move between pages**. A session that survives reload and
navigation means the JWT in `localStorage` and the marker cookie are both being
written and read; that is the acceptance test for the login-loop problem.

If it bounces back to the login page, work through this, in order — do not
disable authentication:

1. Is the page a top-level `https://` document? (An embedded iframe is blocked by
   `X-Frame-Options: SAMEORIGIN` and is not a supported view.)
2. `GET /api/auth/status` → `{"initialized":true}`?
3. `POST /api/auth/login` with the same password → does it return `token`?
   (A 429 means the login rate limit; wait, and check `ARTEX_TRUSTED_PROXIES`.)
4. In devtools → Application → Local Storage: is `artex_token` present after login?
5. Does `GET /api/tasks` with `Authorization: Bearer <that token>` return 200?
6. Do `/api/logs/stream` events arrive (i.e. is the proxy buffering)?

### 4. Stop, start, update

```bash
cd /srv/artex/deploy
sudo docker compose -f upstream/docker-compose.yml -f compose.prod.yml --env-file .env down   # stop
sudo docker compose -f upstream/docker-compose.yml -f compose.prod.yml --env-file .env up -d   # start
```

Update = change the four image variables to new digests, re-run **artex-deploy**
with `skip_provision`. The database volume and `keys/` survive.

### 5. Back up, and prove the backup

```bash
sudo /srv/artex/deploy/backup-run.sh              # archive + upload + rotate
sudo /srv/artex/deploy/restore-run.sh --rehearse  # prove the newest archive restores
```

The rehearsal starts a throwaway project (`artex-restore-test`), decrypts,
loads the dump, starts the panel against it, waits for `/api/health`, then removes
it. The live deployment is never touched. **A backup is not "done" until a
rehearsal has passed.**

`artex-backup` runs daily at 03:20 UTC. It needs `RCLONE_CONF_B64`; without it the
archive stays on the host only, and the readiness table in stage 3 says so.

## Known limits, stated plainly

- **No always-on guarantee from Actions.** The host runs continuously; the
  Actions job does not. If the host stops, nothing restarts it but you.
- **Tunnel uploads**: 100 MB ceiling on Cloudflare Free/Pro if you use the tunnel
  route; the panel accepts 512 MB uploads. Use the DuckDNS/Caddy route for large
  uploads, or split them.
- **WebSocket idle timeout** (~100 s on free plans) may close the embedded shared
  browser view on the tunnel route; it reconnects.
- **`ubuntu-latest` is moving to 26.04**, which does not change this deployment
  because nothing is built on the host, but a runner image change can break a
  pinned action; the actions here are pinned by SHA.
- **Egress enforcement is opt-in and off by default.** `egress-guard` (upstream
  overlay) and the per-task worker proxy both exist. Do not run live-target work
  until enforcement is on and the program policy has been reviewed.
