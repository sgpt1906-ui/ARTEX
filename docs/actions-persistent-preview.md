# Persistent ARTEX state on temporary Actions compute

Status: researched design, **not deployed**. The existing `numes-setup.yml`
workflow is a disposable smoke test, not a persistent public environment.

## Goal and boundaries

Keep a fixed HTTPS URL, console password, saved chats/tasks, evidence, LLM
credentials, and login signing identity while starting ARTEX on demand for bounded
repository-development/test sessions. No swap is required on the Actions runner.

A stable address is not continuous availability. GitHub-hosted jobs are limited
to six hours; queues, cancellation, or infrastructure failures can interrupt a
session. Do not implement an endless self-dispatch or scheduled runner rotation
to turn Actions into an always-on application host. For continuous operation,
move the same image and restored state to an actual container host or VPS.

Sources:
- [GitHub Actions execution limits](https://docs.github.com/en/actions/reference/limits)
- [GitHub Actions product terms](https://docs.github.com/en/site-policy/github-terms/github-terms-for-additional-products-and-features)

## Recommended components

| Concern | Component | What survives a runner replacement |
| --- | --- | --- |
| Application | Full ARTEX image in GHCR, pinned by digest | Backend, embedded UI, bundled tools and browser dependencies |
| Public address | ngrok account-assigned development domain, or Cloudflare named tunnel on an owned domain | Hostname and HTTPS identity |
| Password protection | ARTEX native authentication, initialized before tunnel exposure | Password hash in PostgreSQL |
| Durable state | Versioned, authenticated-encrypted snapshots in a private Drive folder | Database dump, runtime files, signing/encryption keys, mutable skills |
| Runner | Manually started, bounded Actions development/test job | Nothing on its own |

The image must remain free of API keys, login keys, database contents, and runtime
artifacts. `docker commit` is not a persistence solution; neither is an Actions
dependency cache. Pin the restore to a compatible image digest before considering
an application upgrade.

### Fixed URL

**No owned domain:** use the ngrok account's assigned development domain. It stays
the same when the agent restarts, but free-plan traffic quotas and a browser
interstitial apply. Do not promise unlimited traffic or optimal latency. Test
ARTEX's SSE streams and WebSocket features through the chosen tunnel before
calling the full UI verified.

- [ngrok domains](https://ngrok.com/docs/gateway/domains)
- [ngrok free-plan limitations](https://ngrok.com/docs/pricing-limits/free-plan-limits)

**Owned domain:** a remotely managed Cloudflare named tunnel is an alternative.
Reconnect the same tunnel to the newly restored runner, not a newly created
random tunnel each time. A Quick Tunnel is unsuitable: its hostname changes and
the documented service does not support SSE, which ARTEX uses for live updates.

- [Cloudflare tunnel tokens](https://developers.cloudflare.com/tunnel/reference/tunnel-tokens/)
- [Quick Tunnel limitations](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/)

Expose only the console upstream on port 8787. Never publish PostgreSQL or the
recording proxy on 8788. The tunnel agent should be a separate container with no
mount of ARTEX keys, data, Docker socket, or backup credentials. Keep the existing
agent UID isolation and no-new-privileges policy. Do not grant agent processes
access to the GitHub token, tunnel token, Drive OAuth config, or snapshot key.

## Exactly what must be restored

The repository's Compose and auth code require more than a database backup:

- **PostgreSQL:** console password hash/version, profiles, chats, task graph,
  settings, usage, and other relational state. Use a logical dump, not a tar of a
  running database volume.
- **`data/`:** traffic blobs/index, transcripts, task files, evidence, local
  archives and scheduler/runtime files stored under this directory.
- **`keys/secret.key`:** decrypts credentials in the database. Alternatively keep
  a fixed `ARTEX_SECRET_KEY` in an Actions secret; never lose or regenerate it on
  restoration.
- **`keys/jwt.key`:** preserves login signing identity. It must match the restored
  database/password version. Existing browser tokens still expire normally
  (currently seven days in `server/auth.go`).
- **Mutable `skills/` and operator configuration:** preserve changes separately
  from the versioned application image.
- **Manifest:** snapshot ID, creation time, application revision/image digest,
  PostgreSQL version, file checksums and backup format version.

`scripts/backup.sh --with-data` is a useful starting point but **does not include
`keys/`** and does not coordinate a consistent cross-database/files checkpoint.
It is not a complete restore-ready snapshot by itself.

This preserves stored work, not live OS processes. A shell, browser tab, or network
operation inside the old runner cannot resume in place. Tasks may require
application-level recovery after restoration; validate this rather than claiming
uninterrupted execution.

## Drive is an encrypted checkpoint store, not a mounted database disk

Use a dedicated private folder and an authenticated client such as rclone. Keep
all live files on the runner's local filesystem for performance and POSIX
permissions. Never run PostgreSQL directly on a Drive/FUSE mount.

The Drive connector enabled in this conversation lets the assistant manage Drive
files. It does **not** provide a reusable OAuth credential to GitHub Actions. A
runner needs its own authorized Drive remote, stored as an Actions secret. For a
personal My Drive, use an OAuth-authorized user remote; do not assume that sharing
a normal folder with a new service account gives it upload storage quota.

Encrypt snapshots before upload, for example with age and a fixed recipient.
Keep the decryption identity in Actions secrets and an independent password
manager, never beside the backup. rclone `crypt` is another option, but its config
contains sensitive key material: obscured passwords are not secure encryption of
the config itself. Never upload that config with the snapshots.

- [rclone crypt security and configuration](https://rclone.org/crypt/)
- [Drive service-account storage changes](https://forum.rclone.org/t/google-drive-service-account-changes-and-rclone/50136)

Use immutable snapshot names. Upload and verify a complete snapshot before
publishing a latest-manifest pointer. Keep the last several known-good versions;
never replace or prune the only good copy after an upload or restore failure.
Reject unsafe archive paths and verify checksums during restore. A restore error
must abort startup, not silently initialize an empty instance.

## Lifecycle to implement and test

1. Acquire a single-writer deployment lock. Use a fixed Actions concurrency group
   across all branches, not one group per branch; never cancel a running writer
   automatically. An external lease is also needed if more than one repository
   or deployment system can use the same snapshots.
2. Pull the pinned image and restore the latest verified compatible state, or
   require explicit first-install confirmation if no snapshot exists.
3. Start PostgreSQL and ARTEX privately. For first install only, provision the
   chosen password and Numes key via the local authenticated API. On restoration,
   preserve the existing account and signing/encryption identity. Do not use
   `smoke-numes-setup.py`: that helper creates an undisclosed disposable password.
4. Verify readiness, protected APIs, the configured model's tool calling, and
   streaming; only then connect the fixed public tunnel.
5. Run the bounded interactive development/test window. Warn before shutdown.
6. Checkpoint at explicit safe points and before the planned end. For a consistent
   full checkpoint, stop/drain ARTEX writes, dump PostgreSQL, archive data/keys/
   mutable configuration, encrypt, upload, verify, then resume if appropriate.
   Checkpointing a busy environment entails a maintenance pause. Copying a live
   database directory or independently syncing changing files is not equivalent.
7. Close the public tunnel, take the final verified checkpoint, and stop. Reserve
   time for upload well before the job deadline. A cancellation trap is only best
   effort: a hard runner loss can lose all changes since the last checkpoint.
8. In a second clean run, restore and verify the same hostname, password, saved
   work, decryptable profiles, and login identity. Also test an interrupted upload
   and corrupt checkpoint; neither should destroy the last known-good backup.

An initial proposed checkpoint interval is 10 minutes, adjustable for archive size
and acceptable interruptions. **It is a target, not a data-loss guarantee.** For
stronger durability and less interruption, use external persistent PostgreSQL and
a real persistent filesystem/container host. Drive checkpoints alone do not give
zero-data-loss persistence, and an external database alone does not preserve
ARTEX's local runtime files.

## Required configuration before deployment

Set sensitive values in the repository's Actions secrets, not chat, workflow
inputs, committed files, build arguments, logs, or Docker layers:

| Secret | Purpose |
| --- | --- |
| `NUMES_API_KEY` | Dedicated test provider credential |
| `ARTEX_ADMIN_PASSWORD` | Chosen first-install console password |
| `NGROK_AUTHTOKEN` **or** `CLOUDFLARE_TUNNEL_TOKEN` | Reconnect the fixed public tunnel |
| `ARTEX_DRIVE_RCLONE_CONFIG` | Independently authorized Drive remote |
| `ARTEX_SNAPSHOT_AGE_IDENTITY` | Decrypt existing state snapshots |

Non-secret variables: fixed public URL/hostname, dedicated backup folder/remote
path, age recipient, image digest and bounded session duration. Use a protected
Actions environment where possible; only manually dispatch trusted code, never
run this secret-bearing environment for arbitrary pull requests. Scope package
permissions separately between image publication and interactive runtime.

The current GitHub connection returns HTTP 403 for Actions-secret management.
A repository administrator must enter these secrets in GitHub's settings. The
existing test API key has not been persisted into Git or a runtime environment.
No external tunnel/storage credentials have yet been configured, so there is no
public ARTEX link to hand out yet.

## Performance policy

The supplied model report is context, not a configuration specification. The
existing `config/numes-profile.json` is a conservative smoke-test baseline, **not
an empirically optimized production profile**. Do not automatically force its
2,048-token cap or worker limits into the persistent preview.

Before choosing the operational profile, run small, bounded tests with the
actual key: useful-answer rate, tool-call validity, streamed time to usable
content, 429/5xx frequency and p50/p95 latency at several modest concurrency and
output-budget settings. Compare reasoning modes on correctness as well as speed.
Select the highest useful task throughput with acceptable tail latency, not the
highest raw concurrency or reasoning label. Record sanitized aggregate metrics,
never keys, prompts containing credentials, or raw authorization headers.
