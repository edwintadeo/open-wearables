#!/usr/bin/env bash
# PostgreSQL 16, a protected filesystem and a trusted GPG recipient. No plaintext dump.
set -euo pipefail
umask 077
: "${PGHOST:?set an explicit trusted PostgreSQL host or socket}"
: "${PGUSER:?set the database role; use PGPASSFILE or peer authentication}"
export PGCONNECT_TIMEOUT=8
die() {
  echo "STOP: $*" >&2; exit 1
}
[[ $# == 2 && $2 == /* ]] || die "usage: recovery.sh backup|rehearse /absolute/protected/directory"
dir=$2
sql() { psql -X -w -qAt -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
inventory() {
  local db=$1 table
  table=$(sql "$db" "SELECT CASE WHEN to_regclass('public.series_sample') IS NOT NULL THEN 'series_sample' ELSE 'data_point_series' END")
  sql "$db" "SELECT version_num, (SELECT count(*) FROM public.\"user\"),
    (SELECT count(*) FROM public.user_connection), (SELECT count(*) FROM public.$table)
    FROM public.alembic_version"
}
case $1 in
  backup)
    : "${OW_GPG_RECIPIENT:?supply a verified full recovery-key fingerprint}"
    [[ $OW_GPG_RECIPIENT =~ ^[0-9A-Fa-f]{40,64}$ ]] || die "invalid fingerprint"
    [[ $(sql open_wearables "SELECT current_database()") == open_wearables ]] || die "wrong source"
    mkdir -m 700 "$dir"
    cd "$dir"
    inventory open_wearables >before
    [[ $(wc -l <before) -eq 1 ]] || die "unexpected schema"
    pg_dump -w -Fc --no-owner --no-acl --dbname=open_wearables |
      gpg --batch --encrypt --recipient "$OW_GPG_RECIPIENT" --output open_wearables.dump.gpg
    inventory open_wearables >after
    cmp -s before after || die "source changed during backup; pause writers and start over in a fresh directory"
    shasum -a 256 open_wearables.dump.gpg before >SHA256SUMS
    echo "Encrypted snapshot ready. Verify by restoring into an isolated PostgreSQL 16 cluster."
    ;;
  rehearse)
    [[ ${OW_ISOLATED_RESTORE:-} == yes ]] || die "confirm a separate recovery cluster"
    cd "$dir"
    shasum -a 256 -c SHA256SUMS
    [[ $(sql postgres "SELECT count(*) FROM pg_database WHERE datname IN ('open_wearables','medical_companion')") == 0 ]] ||
      die "never rehearse on an instance containing either production database"
    # Two rehearsals can finish within the same second on a small database.
    # Never reuse, overwrite or drop an existing restore.
    db=ow_restore_$(date -u +%Y%m%d%H%M%S)_$$_$RANDOM
    createdb -w --template=template0 "$db"
    gpg --decrypt open_wearables.dump.gpg |
      pg_restore -w --exit-on-error --single-transaction --no-owner --no-acl --dbname="$db"
    inventory "$db" | cmp -s before - || die "schema or row counts differ"
    shasum -a 256 SHA256SUMS >rehearsal.ok
    echo "Verified isolated restore: $db. No service has been redirected."
    ;;
  *) die "unknown operation" ;;
esac
