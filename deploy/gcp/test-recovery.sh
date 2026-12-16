#!/usr/bin/env bash
# Synthetic data only. Two socket-only clusters with no inherited PG connections.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
unset PGSERVICE PGSERVICEFILE PGHOSTADDR PGDATABASE PGPASSWORD PGOPTIONS PGPORT
export PGUSER=ow_fixture PGPORT=58657
dir=$(mktemp -d /tmp/ow-test.XXXXXXXX)
export GNUPGHOME="$dir/keyring"
cleanup() {
  for server in src dst; do
    if [[ -f $dir/$server/postmaster.pid ]]; then
      pg_ctl -D "$dir/$server" -m fast -w stop >/dev/null || return 1
    fi
  done
  gpgconf --kill all || true
  rm -r "$dir"
}
trap cleanup EXIT
mkdir "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key \
  "Synthetic only <fixture@example.invalid>" rsa2048 encr 1d
OW_GPG_RECIPIENT=$(gpg --with-colons --list-keys | awk -F: '$1=="fpr"{print $10;exit}')
export OW_GPG_RECIPIENT
for server in src dst; do
  initdb -D "$dir/$server" --encoding=UTF8 --locale=C --auth-local=trust --auth-host=reject --username="$PGUSER" --no-sync >/dev/null
  pg_ctl -D "$dir/$server" -l "$dir/$server.log" -o "-h '' -k $dir/$server -p $PGPORT -c shared_buffers=16MB" -w start >/dev/null
done
export PGHOST="$dir/src"
createdb open_wearables
createdb medical_companion
sql() { psql -X -w -q -v ON_ERROR_STOP=1 -d open_wearables "$@"; }
sql <<'SQL'
CREATE TABLE public."user"(id int primary key);
INSERT INTO public."user" VALUES (1);
CREATE TABLE user_connection(id int primary key, user_id int references public."user");
INSERT INTO user_connection VALUES (1,1);
CREATE TABLE alembic_version(version_num text);
INSERT INTO alembic_version VALUES ('6b11080054a0');
CREATE TABLE data_point_series(id int, measurement int);
INSERT INTO data_point_series VALUES (1,0),(2,123);
SQL
expect_stop() {
  if "$@" >/dev/null 2>&1; then
    echo "Expected refusal: $*" >&2; exit 1
  fi
}
bash recovery.sh backup "$dir/archive"
export OW_ISOLATED_RESTORE=yes
expect_stop bash recovery.sh rehearse "$dir/archive"
PGHOST="$dir/dst" bash recovery.sh rehearse "$dir/archive"
test -s "$dir/archive/rehearsal.ok"
# Simulate two stage snapshots restored in the same second.
date() { echo 20261216000000; }
export -f date
PGHOST="$dir/dst" bash recovery.sh rehearse "$dir/archive"
PGHOST="$dir/dst" bash recovery.sh rehearse "$dir/archive"
unset -f date
echo corrupted >>"$dir/archive/open_wearables.dump.gpg"
expect_stop env PGHOST="$dir/dst" bash recovery.sh rehearse "$dir/archive"
sql <<'SQL'
ALTER TABLE data_point_series RENAME TO series_sample;
ALTER TABLE series_sample ADD COLUMN is_daily_total boolean;
UPDATE alembic_version SET version_num='e9413ac05e3b';
CREATE TABLE archival_settings(history_rollup_enabled boolean);
INSERT INTO archival_settings VALUES (false);
CREATE TABLE data_migration(name text primary key);
INSERT INTO data_migration SELECT 'aggregate_backfill:'||s FROM unnest(ARRAY[
  'history_recent','history_all','suunto_speed','workout_details','garmin_epoch_windows']) s;
SQL
expect_stop bash check-backfill.sh
sql -c "INSERT INTO data_migration VALUES ('aggregate_backfill:archive_days')"
bash check-backfill.sh
sql -c "INSERT INTO data_migration VALUES ('aggregate_backfill:skipped:demo')"
expect_stop bash check-backfill.sh
sql -c "DELETE FROM data_migration WHERE name LIKE '%skipped%'; UPDATE series_sample SET is_daily_total=true"
expect_stop bash check-backfill.sh
sql -c "UPDATE series_sample SET is_daily_total=false; UPDATE archival_settings SET history_rollup_enabled=true"
expect_stop bash check-backfill.sh
sql -c "INSERT INTO data_migration VALUES ('aggregate_backfill:rollup_recent'), ('aggregate_backfill:rollup_all')"
bash check-backfill.sh
bash recovery.sh backup "$dir/stage1"
PGHOST="$dir/dst" bash recovery.sh rehearse "$dir/stage1"
echo "Isolated backup, restore, integrity and backfill tests passed."
