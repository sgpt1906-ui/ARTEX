# Required secrets and where each one goes

Nothing here is pasted into a workflow file, a compose file or an image. Values
live in exactly two places: **GitHub Actions secrets/variables** (for the deploy
job) and **`/srv/artex/deploy/.env` on the host, mode 600** (for the running
stack). The backup archives are the only other copy, and they are age-encrypted.

## 1. Generate (on your machine or any Linux box)

```bash
openssl rand -base64 32                 # ARTEX_SECRET_KEY  (never rotate casually: it decrypts stored secrets)
openssl rand -hex 32                    # ARTEX_RUNNER_TOKEN
openssl rand -base64 32 | tr -d '/+='   # POSTGRES_PASSWORD
age-keygen -o backup.agekey             # prints the public key: age1...  -> BACKUP_AGE_RECIPIENT
ssh-keygen -t ed25519 -C artex-deploy -f artex-deploy   # ARTEX_SSH_KEY = the PRIVATE key file
```

Keep `backup.agekey` **off the host** as well as on it (password manager). If you
lose every copy, every backup becomes permanently unreadable.

## 2. Repository variables (plain values, visible in logs by design)

| Name | Example | Where it comes from |
| --- | --- | --- |
| `ARTEX_DOMAIN` | `artex-yourname.duckdns.org` | your DuckDNS subdomain |
| `ARTEX_IMAGE` | `ghcr.io/sgpt1906-ui/artex@sha256:…` | artex-images run summary |
| `ARTEX_RUNNER_IMAGE` | `ghcr.io/sgpt1906-ui/artex-runner@sha256:…` | same |
| `ARTEX_WORKER_IMAGE` | `ghcr.io/sgpt1906-ui/artex-worker@sha256:…` | same |
| `ARTEX_EGRESS_PROXY_IMAGE` | `ghcr.io/sgpt1906-ui/artex-egress-proxy@sha256:…` | same |
| `BACKUP_IMAGE` | `ghcr.io/sgpt1906-ui/artex-backup@sha256:…` | built once via the images workflow or on the host |
| `ARTEX_REVISION` | `8d05b6a…` (40 hex) | `deploy/pins.env` |

## 3. Repository secrets

| Name | Required | What it is | If it leaks |
| --- | --- | --- | --- |
| `ARTEX_HOST` | yes | hostname/IP of your VM | nothing secret |
| `ARTEX_USER` | yes | SSH user (needs sudo) | nothing secret |
| `ARTEX_SSH_KEY` | yes | private key for that user | rotate the key pair |
| `POSTGRES_PASSWORD` | yes | database password | database is not published; rotate anyway |
| `ARTEX_RUNNER_TOKEN` | yes | panel ↔ runner bearer token | an attacker on `runner-net` could start workers; rotate + recreate runner |
| `ARTEX_SECRET_KEY` | yes | key for secrets at rest in the DB | rotate only via re-entry of every stored secret |
| `DUCKDNS_TOKEN` | for the DuckDNS route | DuckDNS API token (also used by Caddy's DNS-01) | someone could change your DNS record |
| `ACME_EMAIL` | for the DuckDNS route | Let's Encrypt expiry notices | nothing secret |
| `BACKUP_AGE_RECIPIENT` | for backups | age **public** key | nothing secret |
| `BACKUP_AGE_IDENTITY_B64` | for restores | age **private** key, base64 | every backup becomes readable |
| `RCLONE_CONF_B64` | for Drive backups | base64 of `rclone.conf` (holds an OAuth refresh token) | full access to that Drive folder |
| `CLOUDFLARE_TUNNEL_TOKEN` | only for the tunnel route | tunnel credential | someone could serve content on your hostname |
| `TLS_CERT_B64` / `TLS_KEY_B64` | only for the "own certificate" route | certificate + key, base64 | impersonation of your hostname |

## 4. Model provider key — where it does **not** go

Put the LLM key into the console: **System → LLM**. ARTEX stores it encrypted in
the database with `keys/secret.key`; it is never in `.env`, never in an image,
never in a workflow log. If you prefer `.env`, use `OPENAI_API_KEY` with
`ARTEX_LLM_PROVIDER=openai`, `ARTEX_LLM_BASE_URL`, `ARTEX_LLM_MODEL` — but the UI
path is the one that keeps the key out of every backup manifest and every `ps`.

A key pasted into a chat, an issue or a workflow `env:` block is compromised.
Rotate it at the provider.

## 5. What the deploy job prints, and what it must never print

Prints: image references and digests, service health, HTTP status codes, the URL,
the *path* of the password file, and a readiness table of which secrets are
present (never their values).

Never prints: passwords, tokens, tunnel credentials, the setup token, rclone
config, age identities, SSH keys, session JWTs. `04-start.sh` reads the setup
token inside the container and uses it over loopback; `06-verify.sh` uses the
login response in memory only.

## 6. `GITHUB_TOKEN`

`contents: read` in both the backup and deploy workflows; `contents: read` +
`packages: write` in the image build. No workflow needs a PAT, and none is
configured to receive one.
