# ARTEX supervised deployment — plan and feasibility review

Status: **plan for your approval. No deployment files have been created yet, nothing has been run.**
Prepared 2026-12-02. Branch `arena/e3e7cb08-artex` (fork `sgpt1906-ui/ARTEX`).

---

## 1. Feasibility verdict (read this first)

### 1.1 GitHub Actions cannot host the running installation

I checked the current GitHub terms and runner limits (GitHub Additional Product Terms for Actions,
effective 2026-08-27, plus `docs.github.com/actions/reference/limits` and the hosted-runner
reference). Three independent blockers, any one of which is decisive:

| Blocker | Detail |
| --- | --- |
| Terms | On GitHub-hosted runners, Actions may not be used for "any other activity unrelated to the production, testing, deployment, or publication of the software project associated with the repository", nor as "part of a serverless application", nor to provide a "stand-alone or integrated application or service offering Actions for commercial purposes". A long-lived interactive ARTEX console served to your tablet is exactly that pattern. GitHub may terminate jobs, restrict Actions or suspend accounts. |
| Duration | Hosted-runner job hard limit is **6 hours** (self-hosted 5 days); `timeout-minutes` cannot raise it. You cannot get an always-on session, and simulating one with a relaunch loop is an evasion of the limit — excluded. |
| Architecture | Hosted runners are ephemeral VMs with **no inbound networking**, a fresh disk per job, and no persistence after the job. There is no supported way to reach a browser on a runner except an outbound tunnel from inside an ephemeral job — which is precisely the pattern your last attempt used, and it died with the job. |

There is also a fourth practical point: one licensed user may access an Actions VM at a time, and
usage is monitored.

**Conclusion: I will not build the interactive deployment on Actions.** Two compliant uses remain,
and both are in this plan:

1. **Actions builds and publishes the images** (production of the repository's software — allowed,
   and on this public repo standard runners are free of charge).
2. **Actions can deploy and verify** against a host you control (deployment of the software —
   allowed), with secrets held in GitHub.

### 1.2 Where the session actually runs

A **persistent host** you control. Docker Swarm/Compose runs `artex`, `postgres`, `artex-runner`
and spawns `artex-worker`/`artex-egress-proxy` per task. Your tablet reaches it over normal HTTPS
through an **authenticated named Cloudflare Tunnel** (or Caddy + Let's Encrypt if you prefer no
tunnel). The container is long-lived; only image builds are done in Actions.

### 1.3 What that means for "supervised, verified stages"

| Stage | Where | Verified by |
| --- | --- | --- |
| S0 pin revision, record digests | this repo | commit SHAs, resolved image digests in `deploy/PINS.md` |
| S1 build + publish 4 images | GitHub Actions | run log, `docker manifest inspect` digest per image |
| S2 provision + harden host | your VM (my commands, your approval) | `docker ps`, `ufw`, disk/RAM figures |
| S3 compose up at pinned digests | VM | all services healthy, `POST /api/health` |
| S4 setup token, admin password | VM + browser | you complete `/setup` |
| S5 HTTPS access, tablet login persistence | tunnel + tablet | **you** confirm reload/navigation keeps the session |
| S6 backup, then **restore rehearsal** | VM + storage | restored stack answers `/api/health` and shows your data |
| S7 egress/scope enforcement on | VM | `EGRESS_MODE=enforce` or sandbox allowlist active, probes blocked |

Each stage ends with a written pass/fail, and I state what is verified, unverified and blocked.

---

## 2. What the current code actually needs (this changed)

Your reference commit `e38f58d` (2026-12-02, "fix(auth): pin session tokens to HS256…") is **newer
than this checkout** (`becc47a`) and newer than release `v0.7.1`. Since v0.7.1 the architecture moved
to a split sandbox, and the three images you asked for now exist as first-class components:

| Component | File at pinned rev | Notes |
| --- | --- | --- |
| `artex` (panel: API + UI + SSE) | `Dockerfile` | holds DB creds, `keys/jwt.key`, `keys/secret.key`, LLM keys; **never** mounts `docker.sock` |
| `postgres` 16 | `docker-compose.yml` | pinned by digest already |
| `artex-runner` | `Dockerfile.runner` | the **only** service mounting `/var/run/docker.sock`; `:8789` on internal `runner-net`; requires `Authorization: Bearer $ARTEX_RUNNER_TOKEN` |
| `artex-worker` | `Dockerfile.worker` | per-task, `10001:10001`, read-only rootfs, `cap_drop ALL`, `no-new-privileges`, pids/mem/cpu capped, mounts only `data/tasks/<id>` |
| `artex-egress-proxy` | `Dockerfile.egress-proxy` | per-task allowlist on HTTP CONNECT `:3128` + SOCKS5 `:1080`, DNS pinning, blocks RFC1918/metadata, audit log |
| `egress-guard` (optional overlay) | `egress-guard/` | DNS-driven egress allowlist, `monitor` / `enforce`; Linux + `NET_ADMIN` |

`ARTEX_SANDBOX` now defaults to **`required`**: if the runner is unhealthy, ARTEX refuses to start
tasks rather than falling back to in-container execution. Isolation stays on; I will not set
`ARTEX_SANDBOX=off`.

**Revision pin — choose one:**

- **A (recommended): `8d05b6aff6c84680a4bbe7ded3c31ed10fa24fae`** — upstream `main` today. Contains
  your reference commit plus 20 further fixes, including sandbox runner/worker recovery, timeout
  handling, and the docs correction for the GHCR install path.
- **B: `e38f58d46ef25c8a1929e9ff4809b9fad793e139`** — your exact reference; includes the JWT
  hardening but not the sandbox fixes above.

In both cases nothing floats: images are built from that SHA, tagged with it, and the runtime
compose file references **digests**, not tags.

> Note on your fork: its `main` is 227 commits behind upstream and predates the runner/worker/proxy
> split. Building this checkout would give you the old single-container stack. The build must come
> from the pinned upstream SHA.

---

## 3. Architecture

```
tablet browser ──HTTPS──▶ Cloudflare edge (Access policy)
                              │ named tunnel, outbound only
                              ▼
                    cloudflared ──▶ 127.0.0.1:8787
                                        │
        ┌───────────────────────────────┴──────────────────────────────┐
        │ Docker host (persistent VM)                                  │
        │                                                              │
        │  artex (panel)  ── runner-net ──▶ artex-runner ──docker.sock │
        │     │                                │ per task              │
        │     │                                ▼                      │
        │  postgres (volume pgdata)      artex-worker-<id>  +          │
        │     │                          artex-egress-<id>             │
        │  ./data ./keys ./skills        on internal artex-task-<id>   │
        └──────────────────────────────────────────────────────────────┘
                    │ nightly
                    ▼
        pg_dump + data/ + keys/ ── age-encrypted ──▶ rclone ──▶ your Drive
```

- Only `127.0.0.1:8787` is published. `cloudflared` connects out to Cloudflare; **no inbound port**,
  no public IP needed, no `8787` on the internet.
- `runner-net` is `internal: true`; the runner is never reachable from the tunnel.
- `cloudflared` runs as a compose service with `--protocol http2` (UDP 7844 is unreliable on some
  clouds) and `no-autoupdate`.

### 3.1 Why a named tunnel, and what must be true

Named tunnel requires: a Cloudflare account **and a domain using Cloudflare DNS** (free plan is
fine). It gives a stable hostname, survives restarts, and does not expire like a quick tunnel — the
repeated `1033` errors you saw come from quick tunnels being torn down shortly after the job holding
them dies, which is also why they are excluded from the design.

Checked tunnel constraints that affect ARTEX:

| Constraint | Effect on ARTEX | Mitigation |
| --- | --- | --- |
| GET/SSE responses may be buffered on quick tunnels | ARTEX streams activity over SSE on the same origin (`/api/...`), no `NEXT_PUBLIC_SSE_BASE` needed | named tunnel + `proxy_buffering`-equivalent not required; verified at S5 with a live task |
| WebSocket idle timeout ~100 s on free plan | only affects the embedded shared-browser/CDP proxy if you use it | keepalive; reconnects automatically |
| 100 MB upload ceiling (Free/Pro) | ARTEX allows 512 MB chat uploads and 513 MB nginx body limit | keep single uploads < 100 MB, or use the tunnel's Enterprise path / direct-to-host alternative |
| Tunnel is transport, not authentication | console would be public | ARTEX login **stays on**, plus Cloudflare Access in front, plus `ARTEX_TRUSTED_PROXIES` so rate limiting and HSTS see the real client |

`ARTEX_TRUSTED_PROXIES` must be set to the address ARTEX sees the proxy arrive from (the compose
network gateway, or `cloudflared` if it shares the network). Without it, all logins share one
rate-limit bucket (10/min) and HSTS is not emitted. I will read the actual gateway at S3 and set it
from the observed value, not a guess.

### 3.2 The login loop you hit before — what I will check, not assume

Facts from the pinned source (this changed since your last test):

- The API session token is a JWT kept in **`localStorage`** and sent as `Authorization: Bearer`.
- The `artex_token` **cookie is now a marker (`=1`), not the token**; it exists only for the route
  guard.
- Cookie-authenticated state-changing requests must be same-origin (`Sec-Fetch-Site`/`Origin`), else
  `403`; bearer requests are exempt.
- Response headers include `X-Frame-Options: SAMEORIGIN` and `CSP frame-ancestors 'self'` — an
  **embedded cross-origin preview iframe** is therefore the wrong way to view this app, and matches
  your "no open-in-new-tab" limitation. A normal top-level HTTPS URL is the supported path.
- `Secure` on the cookie follows `window.location.protocol`, so the site must be HTTPS end-to-end
  for the cookie to be written at all.

Diagnosis order at S5 if login still bounces: (1) is the page top-level HTTPS, (2) does `/api/auth/status`
return `initialized:true`, (3) does `POST /api/auth/login` return a token, (4) is it in
`localStorage`, (5) does an authenticated `GET` with `Bearer` return 200, (6) do SSE streams stay
open. I will not disable auth or relax the origin check to make it work.

---

## 4. Secrets and configuration

Values never enter the repo, images, logs or artifacts. You add them in **repo → Settings → Secrets
and variables → Actions** (my `gh` token cannot read or write repo secrets and expires today, so
this part is yours; I will provide the exact names and a checklist).

| Name | Where | Purpose |
| --- | --- | --- |
| `POSTGRES_PASSWORD` | Actions + host `.env` | database password |
| `ARTEX_RUNNER_TOKEN` | Actions + host `.env` | panel ↔ runner bearer token (`openssl rand -hex 32`) |
| `ARTEX_SECRET_KEY` | host `.env` | encryption key for stored secrets (`openssl rand -base64 32`); keep `keys/` on disk too |
| `LLM_PROVIDER`, `LLM_MODEL`, `LLM_BASE_URL` | host `.env` | model selection |
| `LLM_API_KEY` | **better: typed into System → LLM in the UI** | provider key; stored encrypted in the DB, never in git |
| `VM_HOST`, `VM_USER`, `VM_SSH_KEY` | Actions | deploy job (only if you want Actions-driven deploy) |
| `TUNNEL_TOKEN` | host `.env` (mode 600) | named-tunnel credential |
| `CF_ACCESS_AUD`, `CF_ACCESS_TEAM_DOMAIN` | reference only | Cloudflare Access app identifiers (not secrets) |
| `BACKUP_AGE_RECIPIENT` | host | public key for backup encryption (safe to store) |
| `RCLONE_CONFIG` | host, mode 600 | Drive remote (contains an OAuth refresh token — **secret**) |
| `BACKUP_AGE_IDENTITY` | your password manager | private key; needed to restore |

LLM: tell me provider, model and base URL (§8). If you use an OpenAI-compatible gateway on a private
address, `ARTEX_LLM_PRIVATE_ENDPOINTS` must name the exact `host:port`; the default policy is
public-only and I will not weaken it.

`GITHUB_TOKEN` in workflows: `contents: read` + `packages: write` only, on the build job; no PATs.

---

## 5. Persistence and recovery

Images capture **nothing**. State lives in: `pgdata` volume (database, encrypted secrets), `./keys`
(`jwt.key`, `secret.key` — losing `secret.key` makes stored LLM keys/proxies/MCP env unreadable),
`./data` (tasks, evidence, traffic, `egress-audit`), `./skills` (custom skills).

Design (not yet implemented):

1. **Nightly + on-demand** `deploy/backup.sh`: `pg_dump` inside the postgres container, `tar` of
   `keys/`, `data/` (excluding regenerable caches), `skills/`, plus a manifest (pinned SHA, image
   digests, versions). Streamed to `age -r $BACKUP_AGE_RECIPIENT` — no plaintext ever on disk.
2. **Off-host copy** with `rclone copy` to your Drive folder, retention by count, and a failure exit
   code that the launcher surfaces. Google Drive is acceptable for *cold copies of encrypted
   archives*; it is **not** used as a mount for live Postgres data, Docker's storage root, RAM or
   swap.
3. **Restore-on-start**: `deploy/restore.sh` pulls the newest archive, decrypts with
   `BACKUP_AGE_IDENTITY`, `dropdb`/`createdb` + `psql`, untars `keys`/`data`/`skills` with ownership
   fixed, then starts the stack and waits for `/api/health`.
4. **Verified restore (S6)** is a pass criterion: restore into a clean stack, confirm `/api/health`,
   confirm your login works and a known task/finding is present, then tear the rehearsal down.
5. Never rely on job/trap cleanup: backups run from a host timer independently of any session, and
   the restore path is exercised, not assumed.

Accountability: `scripts/backup.sh` in the repo dumps DB + `data/` but does **not** encrypt, does not
cover `keys/`, and has no off-host copy — the deliverable wraps it rather than replacing it.

---

## 6. Operations and safety

- **Duration/billing**: with a VM, the session lasts as long as the VM runs (you stop it; you pay
  for the VM, not for Actions). With Actions only, a job dies at 6 h and takes the disk with it.
  There is no always-on guarantee from any Actions-based path, and no auto-relaunch design.
- **Manual control**: start/stop scripts on the host; optional `workflow_dispatch` workflows with
  `concurrency` and `timeout-minutes`, explicit `permissions`.
- **No live-target work in this phase.** No scanning, exploitation or report submission. Before any
  later authorized testing: `ARTEX_SANDBOX=required`, per-task allowlist, `egress-guard` in
  `enforce`, and the HackerOne program policy reviewed with you first.
- **Fork hygiene**: because your fork is public and 227 commits behind, I do not plan to make it the
  deployment source of truth; the build pins the upstream SHA. No secrets are ever committed.

---

## 7. Deliverables and acceptance checklist

| # | Deliverable | Done when |
| --- | --- | --- |
| D1 | `deploy/PINS.md` | revision SHA + 4 image digests recorded |
| D2 | `.github/workflows/artex-images.yml` | 4 images pushed to GHCR, digest printed, no secrets in logs |
| D3 | `deploy/compose.prod.yml` | digest-pinned services, no published port except loopback, sandbox required |
| D4 | `deploy/cloudflared/` + Access setup | stable hostname, HTTPS, Access policy documented |
| D5 | `deploy/backup.sh`, `deploy/restore.sh`, `deploy/rclone.conf.example` | encrypted archive off-host; restore rehearsed |
| D6 | `deploy/RUNBOOK.md` | launch, login, stop, backup, restore, troubleshooting |
| D7 | `deploy/SECRETS.md` | exact secret names + where each is set |
| D8 | verification log | stage-by-stage pass/fail with evidence |

Acceptance (all required before "done"): 4 images published and digest-pinned · stack healthy with
sandbox required · worker image contains the tooling your first task needs (checked against
`docs/SANDBOX.md` "Tool availability in required mode", not assumed) · `artex-runner` healthy with a
bearer token · HTTPS hostname reachable on the tablet · **you confirm login survives reload and
navigation on the tablet** · SSE stream renders live during a task · nightly encrypted backup exists
off-host · a restore rehearsal passes · egress allowlist enforced.

---

## 8. Decisions I need from you

1. **Host** — Google Cloud `e2-micro` free tier (1 GB RAM, add 3 GB swap; builds are done in Actions
   so the host only runs containers), a paid `e2-small`/`e2-medium`, an Oracle Always-Free ARM
   instance, or a server/VPS you already have.
2. **Domain + tunnel** — a domain already on Cloudflare (named tunnel + Access), a domain elsewhere
   (I'd move NS to Cloudflare), or no domain (then DuckDNS + Caddy/Let's Encrypt instead of a tunnel).
3. **LLM** — provider, model, base URL; and whether the key goes into the UI's System → LLM page
   (recommended) or a host `.env`.
4. **Backups** — rclone to Google Drive (needs its own OAuth client and a one-time
   `rclone authorize "drive"` on a machine with a browser — I cannot do that for you), or
   age-encrypted archives you download, or defer backups to a second phase.

Also tell me which revision pin you want (§2): **A** `8d05b6a` (recommended) or **B** `e38f58d`.

---

## 9. Verified / unverified / blocked right now

**Verified in this environment**
- Fork `sgpt1906-ui/ARTEX` is public, you are ADMIN, `main` = `becc47a`, 227 commits behind upstream.
- Reference commit `e38f58d` exists upstream and in the fork's history; it is *newer* than `main`.
- Upstream latest release `v0.7.1`; runner/worker/egress-proxy Dockerfiles and their compose wiring
  exist at `8d05b6a`; `release.yml` already builds those three images for `linux/amd64,linux/arm64`.
- This checkout's compose files predate the sandbox split — do not build from it.
- Sandbox/isolation behavior, auth token model, security headers, reverse-proxy and backup guidance
  read at the pinned revision (summarised above).

**Unverified / blocked here**
- **No Docker, no Go, 2 vCPU / 3.8 GB / 20 GB disk in this sandbox** → I cannot build, run or
  health-check anything from here; every runtime claim will come from Actions logs or your host.
- Actions secrets/variables/environments and Actions enablement on the fork: `403` with the current
  token (no OAuth scopes; expires 2026-12-03 00:29 UTC).
- GHCR package list: `403` (needs `read:packages`). Image availability will be confirmed per-digest
  from the build run instead.
- Whether the ~6 GB panel image fits a 14 GB hosted runner while pushing (likely, not proven) —
  watched at S1.

Nothing above changes the plan's shape; items 1–4 in §8 are what unblock execution.
