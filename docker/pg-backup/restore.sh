#!/bin/sh
# Restore ONE tenant database from a backup run, leaving every other database untouched.
#
# Usage (inside the container): /restore.sh <db> [<timestamp>|latest]
# From the host, use `make restore DB=<db> [AT=<timestamp>]`, which confirms first.
#
# The database is not dropped. pg_restore --clean replaces its contents inside a single
# transaction, so the restore is all-or-nothing, and the executor's tenant provision job can never
# race it by re-creating an empty database in a gap. Roles are not touched: they are provisioned
# from postgres/tenants/ and the tenant password file (managed by Ansible in
# production, docker/.env locally), not from the dump.
set -eu

# shellcheck disable=SC1091  # written by entrypoint.sh at container start
. /etc/backup.env
umask 077

export PATH PGHOST PGPORT PGUSER
PGPASSWORD="$(cat "$PASSWORD_FILE")"
export PGPASSWORD

log() { echo "[pg-restore] $*"; }

db="${1:-}"
at="${2:-latest}"
[ -n "$db" ] || { echo "Usage: $0 <db> [<timestamp>|latest]"; exit 1; }
case "$db" in
  postgres|template0|template1|''|*[!a-z0-9_]*) log "ERROR: invalid tenant database $db"; exit 1;;
esac
case "$at" in
  latest) ;;
  ????[0-9]*)
    echo "$at" | grep -Eq '^[0-9]{8}T[0-9]{6}Z$' || { log 'ERROR: invalid timestamp'; exit 1; } ;;
  *) log 'ERROR: invalid timestamp'; exit 1;;
esac

if [ "$at" = "latest" ]; then
  file=""
  # Run directories are named by UTC timestamp, so glob order is chronological; keep the last.
  for f in "$BACKUP_DIR"/*/"$db".dump; do
    [ -f "$f" ] && file="$f"
  done
else
  file="${BACKUP_DIR}/${at}/${db}.dump"
fi

if [ -z "$file" ] || [ ! -f "$file" ]; then
  log "ERROR: no dump of ${db} found${at:+ for ${at}}. Available:"
  ls -1 "$BACKUP_DIR"/*/"$db".dump 2>/dev/null || log "  (none)"
  exit 1
fi

# Refuse malformed dumps before disconnecting clients. pg_restore --list is read-only.
pg_restore --list "$file" >/dev/null || { log 'ERROR: dump is unreadable'; exit 1; }

exists="$(echo "SELECT 1 FROM pg_database WHERE datname = :'db'" | psql -X -At -v db="$db" -d postgres)"
[ "$exists" = "1" ] || {
  log "ERROR: database ${db} does not exist. Let the tenant provision job create it first."
  exit 1
}

log "terminating connections to ${db}"
echo "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
       WHERE datname = :'db' AND pid <> pg_backend_pid()" \
  | psql -X -At -v db="$db" -d postgres >/dev/null

log "restoring ${file} into ${db}"
pg_restore --clean --if-exists --single-transaction --exit-on-error \
  --dbname="$db" "$file"

log "done"
