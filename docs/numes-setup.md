# ARTEX + Numes, with swap

This setup follows the user-supplied Numes graph report dated 2026-12-04. Its
measurements are observations, not provider guarantees. No API key from the report
is included in the repository.

## GitHub Actions: build and verify a disposable install

The **ARTEX Numes setup (swap)** workflow:

1. Enables at least **8 GiB active swap** on the Ubuntu runner before building.
   Existing swap is preserved; `/etc/fstab` is not changed.
2. Builds the complete Docker image from the checked-out commit (embedded web UI,
   Go backend, and the Dockerfile's bundled tools).
3. Starts PostgreSQL 16 and ARTEX using the supported Compose deployment. Console
   and recording-proxy ports remain loopback-only; agent isolation is not disabled.
4. Claims the fresh install with a random disposable password, verifies the
   protected API, and saves/activates `config/numes-profile.json`.
5. Sets two workers and a one-task concurrency limit, restarts ARTEX, and checks
   that the settings, profile, keys, and admin session persist.
6. Optionally tests the saved profile against Numes if the repository Actions
   secret **`NUMES_API_KEY`** is set. Missing key is explicitly reported as
   **SKIPPED**, not a successful live test. No exploration/scanning tasks are run.
7. Uploads a seven-day artifact containing the built Linux amd64 binary with its
   embedded UI, skills, start script, profile template, SHA256SUMS, and a sanitized
   setup report. It never uploads the database, `.env`, keys, or runtime logs.
8. Tears down the containers, database volume, and private state.

The session branch automatically runs this workflow when its setup files change.
Once the workflow is on the default branch, it can also be run from **Actions →
ARTEX Numes setup (swap) → Run workflow**, selecting the desired branch.
A failed run on the session branch can be retried with `gh run rerun RUN_ID`.

Set the key in **Repository Settings → Secrets and variables → Actions → New
repository secret**. The workflow has no pull-request trigger and only read access
to repository contents. Use a dedicated low-privilege Numes key. Do not paste it
into Git, workflow inputs, or logs.

**Actions is not permanent hosting.** There is no public console URL on a hosted
runner, and the verified install is removed when the job finishes. For an
interactive/persistent console use the same checkout on a Linux Docker host below.
The downloadable binary requires an existing PostgreSQL database and does not
include the Docker image's external reconnaissance tools or browser runtime.

## Persistent Linux Docker host

Use a native Linux filesystem with sufficient disk space (allow at least 8 GiB
for the swap file in addition to Docker build layers and runtime data):

```bash
bash scripts/setup-swap.sh 8 /mnt/artex.swap
cp .env.example .env
# Edit .env: choose a strong POSTGRES_PASSWORD. Leave cloud API keys empty;
# save the Numes credential only in the Numes profile after first-run setup.
docker compose up -d --build
docker compose logs artex | grep 'Setup token'
```

If `/mnt` does not exist, choose an existing directory on a swap-capable filesystem.
The helper refuses to overwrite any existing file and fails if `swapon` is not
permitted. It does not claim success merely because `mkswap` succeeded. The file
is intentionally **not persistent across reboot** unless an operator adds an
appropriate `/etc/fstab` entry after checking the host configuration. Do not
commit a swap file to the repository.

Use an SSH tunnel for remote access:

```bash
ssh -L 8787:127.0.0.1:8787 user@your-host
```

Open `http://localhost:8787`, claim the install using its one-time token, and choose
a strong console password. In **System → LLM**, create/activate a profile with the
values in `config/numes-profile.json` and your new Numes API key. The template is
also a `POST /api/llm/profiles` payload (supply `api_key` only at submission); the
returned numeric ID is activated via `POST /api/llm/profiles/active` with `{"id":ID}`.
Do not set just `ARTEX_LLM_*` environment variables: that path does not populate
all of the reasoning, output-cap, and limiter settings in this profile.

Set **workers = 2**, **task concurrency enabled = true**, **task concurrency limit
= 1** in System settings. `scripts/smoke-numes-setup.py` is **only for disposable
CI installs**: it creates an undisclosed random admin password and is not an
interactive installation script.

### Important profile choices

| Setting | Value | Reason |
| --- | --- | --- |
| Format | `openai` | Plain `/chat/completions`, not Responses or Anthropic Messages |
| Base URL | `https://api.numes.ai/api/v1` | ARTEX appends `/chat/completions` |
| Model | `deepseek/deepseek-v4.1-flash:free` | Free model tested in the supplied report |
| Reasoning effort | `none` | Explicit; blank inherits the gateway's reported high default |
| Thinking type | blank | Do not send an unrelated thinking toggle |
| Streaming | true | Report found streaming usable with reasoning disabled |
| Max tokens | 2,048 | Headroom below the report's estimated ~3,200-token timeout ceiling |
| Max tokens field | blank | Means `max_tokens`, not `max_completion_tokens` |
| Context window K | 896 | 917,504 input tokens / 1,024; conservative reported input ceiling |
| Shared rate limits | 2/s, 120/min | Below the reported 150–230/min sustained throughput |
| Retries | bounded, 2-second intervals | Avoid retry storms on shared-pool overload |

Worker/task caps reduce concurrency but are not a hard global six-request
semaphore: planners, interactive chats, and other clients also use capacity.
Limits are per ARTEX profile/provider, not a guarantee across multiple installs
sharing the same key. Swap helps memory pressure, not provider limits or network
latency. Long replies can still time out; break large code outputs into smaller
turns. No embeddings endpoint is configured because the supplied report found no
working embeddings provider.

To remove swap created by the helper when the host no longer needs it:

```bash
sudo swapoff /mnt/artex.swap  # requires enough free RAM; can fail under pressure
sudo rm /mnt/artex.swap      # only after swapoff succeeds
```
