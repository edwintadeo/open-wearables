# Sandtuari Connect: controlled Open Wearables upgrade

This is an **upgrade of existing services only**, not a bootstrap. Run from a clean checkout.
The three deploy scripts default to read-only checks. They do not create services, replace
secrets, change IAM, or set a different OAuth host. Never run with shell tracing on.
The existing API and portal must still use the registered Cloud Run URLs. Verify callbacks
with Withings and Polar and retain the portal origin and both Sandtuari origins. For stage 2
the mobile redirect list is merged with the existing list. No automatic provider re-registration.

## Rehearsal and maintenance gates

1. Run `bash deploy/gcp/test-upgrade.sh` (mocked GCP), then
   `bash deploy/gcp/test-recovery.sh` with PostgreSQL 16 binaries, GPG, jq and shasum
   available. The latter creates two disposable local clusters and synthetic data.
   Run `bash deploy/gcp/deploy-cloud-run-api.sh` **without flags** to verify live
   configuration, not to deploy. An IAM, callback, network, CPU or routing mismatch
   must be investigated before proceeding. No paid environment is created by these checks.
2. Agree on a window and operator. Record the four active image digests, revision IDs,
   traffic, secret versions and Redis configuration in a restricted release log.
   Drain provider writes and queues; avoid overlapping schedulers and workers on
   different schema versions. Freeze wearable writes through verification, account
   for provider retries, and leave patient onboarding in Companion independent.
   Starting even an unserved API container runs migrations! Do not test a candidate
   against live SQL. A schema downgrade can lose data; never rely on it for rollback.
3. Before **each** stage take a fresh successful on-demand backup of the shared Cloud SQL
   instance, plus an encrypted logical backup of **only** `open_wearables`. Use a trusted
   Cloud SQL proxy socket with explicit PGHOST and PGUSER, a protected PGPASSFILE or
   peer authentication, and a verified GPG recipient fingerprint. Ensure the role can
   read all OW tables. Keep the archive and inventory outside the repository in a
   restricted directory with an approved retention policy. Never export credentials in logs.
4. Set `OW_GPG_RECIPIENT` to the verified fingerprint and `OW_BACKUP_DIR` to a new
   absolute directory. Run `bash deploy/gcp/recovery.sh backup "$OW_BACKUP_DIR"`.
   On an **isolated** compatible PostgreSQL 16 target, point PGHOST and PGUSER at
   that cluster, use the authorized decryption key, then run
   `OW_ISOLATED_RESTORE=yes bash deploy/gcp/recovery.sh rehearse "$OW_BACKUP_DIR"`.
   Never use the shared instance for this test. It creates a new database, checks
   Alembic revision, user, connection and measurement counts, and writes a receipt.
   Also validate the expected tables, data sources, aggregate totals, roles and grants;
   counts alone are insufficient. Securely dispose of test data after approval.
5. Restore PGHOST and PGUSER to the verified OW source. Confirm that the source is
   on the intended instance, the backup files and receipt are trusted, and no new
   writes occurred. Set `OW_BACKUP_ID` to the successful Cloud SQL on-demand backup
   ID. Both backups must be less than two hours old at migration time. Renew if needed.

## Release order (requires separate production authorization)

Scaling may clear the service's retirement reason. When latest-created differs
from latest-ready, the checks require the exact unserved revision to be retired,
inactive, owned by this service and pinned to the live digest. A pending
generation, split, tag, configuration drift or unverified revision stops release.
To build ahead of the pause, use submit_tracked from the approved clean commit.
Pass OW_BUILD_ID to the corresponding invocation. The build must have
succeeded for that component's commit tag and match the registry digest.
For a deployment-only follow-up, OW_BUILD_SHA can name the earlier built
ancestor only when the component and build configuration are identical.
The API and both background services must be in manual scaling at zero
before updating. A pinned service can keep reporting the previous ready name:
the paused route checks latest-created, service UID, nonce, container spec,
image digest and inactive/retired conditions. Routing can start migrations
even at zero. Verify the pinned revision before restoring automatic scaling,
worker first for the backfill. Keep beat and external refresh off until safe.
All application processes keep third-party usage telemetry off.

Use the exact reviewed commit of each stage. Set `OW_APPROVED_SHA` to its full SHA
and `OW_MAINTENANCE` to the corresponding `stage-N` only for the approved window.
Run `bash deploy/gcp/deploy-cloud-run-api.sh --apply`, then
`bash deploy/gcp/deploy-cloud-run-workers.sh --apply`. The latter pins worker and
beat to the API digest. Verify routing, a single scheduler, execution of background
jobs, provider callbacks and error logs. Traffic changes alone do not stop workers.

- **Stage 1**: PR #2 (0.11.0); never merge it. Expected start: `6b11080054a0`.
  Wait for backfill at `e9413ac05e3b`. Run `bash deploy/gcp/check-backfill.sh` on
  the correct OW source. All required steps, including history_recent and history_all,
  must be complete, no skipped sources, and no remaining flagged daily samples.
  Investigate failures rather than editing markers. Reconcile pre/post counts, individual
  samples and aggregate totals. Verify Companion daily activity on a controlled account
  after its compatibility PR is deployed. Leave its daily flag off on 0.5.x.
- **Stage 2**: PR #1 only after the stage 1 checks and a second backup/restore.
  Run API and worker steps as above and only here run
  `bash deploy/gcp/deploy-cloud-run-frontend.sh --apply`. Validate the portal,
  web and mobile OAuth returns, dates, source selection, steps, active energy, distance,
  sleep, weight and historical samples before resuming writes. Confirm that no
  service holds an old schema connection and that the refresh job succeeds.
- **Stage 3**: Withings activity checkpoints. Require the completed stage 2
  schema `56739737c41a` and fresh backups with a verified restore. Update the API
  and background services only. Confirm `84d602a53cfe` and the new
  `activity_sync_state` table before resuming the worker and beat. Verify
  activity by date and source, then repeat the pull to check idempotence.
- **Stage 4**: runtime identity only; require `84d602a53cfe` before and after.
  Use the default production Docker target, never Compose's development target.
  Verify the image with `bash deploy/gcp/test-runtime.sh IMAGE` on a Docker host.
  Keep the backup/restore gates: the API still executes startup migrations.
  Deploy the API, worker and beat from the same digest, leaving the portal alone.
  Check for UID/GID 10001 in each service's startup logs, no permission errors,
  one active scheduler and a repeated Withings pull without duplicate totals.
  Beat writes its local schedule under `/home/ow`; no write access to application
  or dependency directories, new IAM grants or persistent volumes are needed.

## Reading providers only on demand

`on-demand.sh` keeps the worker and beat at zero instances, so nothing reads a provider
until someone asks. It needs an API deployed from the same commit: that deploy sets
`INLINE_PULL_SYNC=true`, which runs requested pulls and the first pull after connecting
inside the API, and `PULL_SYNC_LOOKBACK=2d`, which picks up measurements that reached the
provider after the previous read.

| Command | Effect |
| --- | --- |
| `bash deploy/gcp/on-demand.sh` | Read-only checks and the current scaling of both services |
| `... --apply` | Creates or refreshes the job `open-wearables-daily`, runs it once, schedules it daily, then scales both services to zero |
| `... --restore` | Returns both services to automatic scaling and pauses the schedule; hourly pulls resume |

`--apply` and `--restore` need `OW_APPROVED_SHA`, a clean tree and
`OW_MAINTENANCE=on-demand`. `--apply` also needs `OW_SCHEDULER_SA`, a service account
holding `roles/run.invoker` on the job; the script never changes IAM and stops with the
missing grant. It scales nothing down unless the job has just succeeded.
`OW_DAILY_SCHEDULE` changes the time (default 04:17, Europe/Madrid).

Before `--apply`, deploy the Companion version with "Actualizar ahora", confirm that a
read works, and set `OPEN_WEARABLES_ON_DEMAND=true` there. Otherwise patients have no way
to request a read, and Companion reports a stalled connection after 3 hours without one.

The job starts a temporary worker, runs what is queued plus beat's upkeep, and stops when
nothing is left, after 20 minutes at most. It never queues the hourly pull. What waits for
it: Health Connect and other SDK uploads, provider webhooks, Garmin backfills, historical
pulls started from the portal, and the copy of a pull for a second profile sharing the same
provider account.

The API must keep one instance and CPU always allocated, as it does now: a pull continues
after its response is sent. Run `--apply` again after every upgrade, since the job keeps the
image it was created with. Stop the schedule during an upgrade, like beat.
Companion's own cache refresh is a separate scheduled job; it reads Open Wearables, not the
provider, and is not changed here.
Test the switch without cloud access with `bash deploy/gcp/test-on-demand.sh`.

## Recovery

Stop all OW writers, workers and scheduled jobs. Never restore the shared instance
in place: doing so can overwrite newer Companion admissions. Use the verified isolated
restore or restore the Cloud SQL backup to a separate instance and extract only OW.
Reconcile writes since the snapshot and any missed provider events. Verify ownership,
grants, encryption keys and connector compatibility before changing only OW database
references. Keep the failed database intact for investigation. Use the four recorded
pre-stage images together, isolate stale queues, verify OAuth and measurements,
then resume each worker and the single scheduler. Verify Companion separately.
Restoring or switching production targets requires explicit operator approval.
