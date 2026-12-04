# ARTEX + Numes setup verification

The **ARTEX Numes setup verification** workflow builds and verifies a disposable
Compose installation. It is **not a hosted public UI**, and its settings are a
smoke-test baseline rather than a claim of best model performance.

For the requested fixed public URL and state that survives temporary Actions
runs, see [Persistent preview design](actions-persistent-preview.md). That document
separates application images, durable state, public routing, and native password
authentication, and identifies the external credentials needed before deployment.

## Disposable verification workflow

`.github/workflows/numes-setup.yml` is now manually triggered, not automatically
started by pushes. It does not allocate or require swap on GitHub Actions.

It builds the full Docker image from the checked-out commit, starts PostgreSQL 16
and ARTEX privately, initializes a random disposable admin password, saves a Numes
profile, and checks persistence after restarting the ARTEX container. It optionally
runs a minimal provider connection test when `NUMES_API_KEY` is supplied as a
repository Actions secret. Missing credentials are reported as skipped, not as a
successful live provider test. No scanning tasks are started.

The workflow uploads a seven-day artifact with the built Linux amd64 binary,
embedded UI, skills, start script, checksums, and sanitized report. The downloadable
binary needs PostgreSQL and does not include the Docker image's external tools or
browser dependencies. Runtime containers, data, database volume, keys, and the
private `.env` are deleted after this **disposable** verification.

Do not use `scripts/smoke-numes-setup.py` to provision a public instance: it is
specifically for fresh disposable CI stacks and generates an undisclosed password.
Do not use its teardown steps for a persistent preview without first implementing
and verifying the durable-state lifecycle.

## Profile template is not an optimized deployment policy

`config/numes-profile.json` is the conservative baseline used by the existing
smoke test. It uses OpenAI Chat Completions, an explicit reasoning effort of
`none`, a 2,048-token output cap, and conservative shared rate limits. The smoke
helper also limits workers and concurrent tasks.

The user-supplied report informed that initial test; it is not a requirement to
copy those settings into the requested deployment. The persistent preview should
be tuned using bounded live tests of useful task throughput, answer quality,
tool calling, latency, overload errors, reasoning settings and output budgets.
Do not treat maximum reasoning effort or maximum concurrency as proof of better
performance, and do not call the baseline empirically optimal.

The UI now distinguishes the explicit reasoning value `none` from an omitted
setting, so editing a saved profile no longer silently changes its meaning.

## Local swap is optional

For this constrained sandbox or another Linux machine that needs it:

```bash
bash scripts/setup-swap.sh 8 /mnt/artex.swap
```

Choose an existing directory on a swap-capable filesystem with enough free disk.
The helper preserves existing swap, refuses to overwrite existing files, verifies
activation, and does not change `/etc/fstab`. It fails if the host forbids swap;
it does not pretend that writing a swap file alone enabled it. This is optional
host memory management, not an ARTEX or Actions deployment prerequisite.

Remove it only after successful deactivation:

```bash
sudo swapoff /mnt/artex.swap && sudo rm /mnt/artex.swap
```
