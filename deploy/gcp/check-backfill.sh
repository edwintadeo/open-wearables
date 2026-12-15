#!/usr/bin/env bash
# Read-only gate. Exit nonzero on any skipped source, unreadable DB or missing marker.
set -euo pipefail
: "${PGHOST:?set the verified Open Wearables database host or Cloud SQL proxy socket}"
: "${PGUSER:?set the Open Wearables database role}"
export PGCONNECT_TIMEOUT=8 PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=30000"
ok=$(psql -X -w -qAt -v ON_ERROR_STOP=1 -d open_wearables <<'SQL'
WITH required(step) AS (
  VALUES ('suunto_speed'), ('workout_details'), ('history_recent'), ('history_all'),
         ('garmin_epoch_windows'), ('archive_days')
  UNION ALL
  SELECT step FROM (VALUES ('rollup_recent'), ('rollup_all')) opt(step)
  WHERE EXISTS (SELECT 1 FROM archival_settings WHERE history_rollup_enabled)
)
SELECT current_database()='open_wearables'
  AND (SELECT version_num FROM alembic_version)='e9413ac05e3b'
  AND (SELECT count(*) FROM archival_settings)=1
  AND NOT EXISTS (SELECT 1 FROM required r WHERE NOT EXISTS (
    SELECT 1 FROM data_migration WHERE name='aggregate_backfill:'||r.step))
  AND NOT EXISTS (SELECT 1 FROM data_migration WHERE starts_with(name,'aggregate_backfill:skipped:'))
  AND NOT EXISTS (SELECT 1 FROM series_sample WHERE is_daily_total IS TRUE);
SQL
)
[[ $ok == t ]] || {
  echo "STOP: stage 1 incomplete, unexpected schema, skipped sources or remaining daily samples" >&2; exit 1
}
echo "Stage 1 complete; no skipped sources or remaining daily samples."
