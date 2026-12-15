# Open Wearables on Google Cloud Run

## Scope

This folder prepares the Sandtuari deployment of Open Wearables on Google Cloud Run.

Phase 1 deploys only the API service:

- Cloud Run service: `open-wearables-api`
- Region: `europe-west1`
- Artifact Registry: `open-wearables`
- Cloud SQL instance: `app-seguimiento-nutricion:europe-west1:medical-companion-db`
- Database: `open_wearables`
- Runtime service account: `open-wearables-run@app-seguimiento-nutricion.iam.gserviceaccount.com`

Workers, beat, Redis/Memorystore and Svix are intentionally separate follow-up steps.

## Preflight

Required infrastructure:

- Artifact Registry repo `open-wearables`.
- Cloud SQL database `open_wearables`.
- Cloud SQL database `svix`.
- Cloud SQL user `open_wearables_app`.
- Secret Manager secrets:
  - `open-wearables-db-instance-connection-name`
  - `open-wearables-db-name`
  - `open-wearables-db-user`
  - `open-wearables-db-password`
  - `open-wearables-secret-key`
  - `open-wearables-admin-email`
  - `open-wearables-admin-password`
  - `open-wearables-api-key`
  - `open-wearables-redis-host`
  - `open-wearables-redis-port`
  - `open-wearables-redis-password`

The runtime service account needs:

- `roles/cloudsql.client`
- secret-level `roles/secretmanager.secretAccessor` on the `open-wearables-*` secrets

## Deploy API

Default deploy is private. That is deliberate until OAuth callbacks and domain mapping are ready.

The API is attached to the `default` VPC/subnet and sends private-range traffic through Direct VPC egress so it can reach Memorystore Redis.

```bash
./deploy/gcp/deploy-cloud-run-api.sh
```

To expose the service publicly later:

```bash
ALLOW_UNAUTHENTICATED=true ./deploy/gcp/deploy-cloud-run-api.sh
```

`CORS_ORIGINS` must be JSON because `pydantic-settings` treats list fields as complex values:

```bash
CORS_ORIGINS='["https://sandtuari.fit","https://wearables.sandtuari.fit"]' ./deploy/gcp/deploy-cloud-run-api.sh
```

`API_BASE_URL` builds the provider OAuth callback (`${API_BASE_URL}/api/v1/oauth/<provider>/callback`). It must match the callback registered with each provider (Withings, Polar...). If production still uses the Cloud Run `*.run.app` URL as callback, pass it explicitly instead of relying on the script default.

### OAuth redirect allowlist

Since the post-0.11.0 upstream releases (stage 2 below), `GET /api/v1/oauth/{provider}/authorize` requires credentials (API key, developer/SDK token or connect token) and validates `redirect_uri`:

- `http(s)` redirects are matched by **origin** against `FRONTEND_URL` and `CORS_ORIGINS`.
- Custom-scheme (mobile deep-link) redirects must be listed **exactly, without query string**, in `OAUTH_REDIRECT_ALLOWLIST` (comma-separated).

The script default covers the Companion mobile app (`santuaricore`, `sandtuarihcdiagnostic`, `sandtuarihcpreview` returning to `/dispositivos`). Add new app schemes or return paths there before shipping them.

## Cloud SQL

The app supports Cloud SQL Unix sockets through:

```text
DB_INSTANCE_CONNECTION_NAME=app-seguimiento-nutricion:europe-west1:medical-companion-db
```

When this variable is set, the app builds its PostgreSQL URL with:

```text
host=/cloudsql/app-seguimiento-nutricion:europe-west1:medical-companion-db
```

Do not use public IP access as the default production path.

## Deploy worker and beat

The Celery worker and beat are deployed as private Cloud Run services with min/max instances fixed to 1.

```bash
./deploy/gcp/deploy-cloud-run-workers.sh
```

Both services expose a tiny local HTTP health listener because Cloud Run services require listening on `PORT`, while Celery itself does not expose HTTP.

## Svix decision

Svix is disabled in Phase 1 with:

```text
OUTGOING_WEBHOOKS_ENABLED=false
```

Reason:

- Sandtuari does not yet have the final webhook receiver for wearable events.
- API/worker/beat can run without outgoing webhooks.
- Enabling Svix now would add another public/internal service and event surface before it is used clinically.

When Sandtuari is ready to consume events, deploy self-hosted Svix privately first, then set `OUTGOING_WEBHOOKS_ENABLED=true` and `SVIX_SERVER_URL` to the internal Svix URL.

## Known follow-up

Before enabling provider OAuth:

- Map `wearables.sandtuari.fit`.
- Set `API_BASE_URL=https://wearables.sandtuari.fit`.
- Register exact OAuth callback URLs with each provider.
- Implement Sandtuari-side patient consent gate.

## Upgrading from the May 2026 fork (0.5.x)

Production was deployed from `sandtuari-connect` (upstream 0.5.2). Upstream migrations force a **two-stage** upgrade and the schema change is **not reversible** (migration `6c49f0f8fba2` has no downgrade):

1. **Back up Cloud SQL** (on-demand backup) before touching anything. Restoring it is the only rollback.
2. **Stage 1:** deploy API, worker and beat built from upstream tag `0.11.0` plus the two Cloud Run commits of this branch. Startup runs migrations and enqueues the aggregate backfill.
3. Wait until the worker finishes the backfill: `data_migration` must contain `aggregate_backfill:history_recent` and `aggregate_backfill:history_all` rows (they are written only when a backfill run completes cleanly).
4. **Stage 2:** deploy this branch (latest upstream). Migration `020b44b2a5a2` aborts with a `RuntimeError` if stage 1 backfill has not completed while `series_sample` has data.

Behaviour changes to check after the upgrade:

- Series type `energy` is renamed to `active_energy`; consumers querying `energy` must be updated.
- OAuth `authorize` requires credentials and a valid `redirect_uri` (see above).
- Withings is now the upstream implementation (pagination, Notify webhooks, workouts); `WITHINGS_WEBHOOK_TOKEN` is optional.
- The developer portal frontend is now SvelteKit/Bun. It reads `VITE_API_URL` at runtime; the Sandtuari branding must be re-applied on top of it.
