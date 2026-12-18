#!/bin/sh
# Take one backup run — cluster globals plus one dump per tenant database — then prune anything
# past the retention horizon. Invoked by crond (with an almost empty environment) and by
# `make backup`.
#
# Layout: /backups/<timestamp>/globals.sql.gz   roles and their attributes (pg_dumpall -g)
#         /backups/<timestamp>/<db>.dump        pg_dump custom format, one per database
#
# Per-database dumps are what make a single tenant restorable on its own (restore.sh) without
# rolling every other service back with it.
set -eu
# Without pipefail a pg_dumpall failure is masked by gzip's exit 0, and we would happily rename a
# truncated dump into place. shellcheck flags this as non-POSIX; the alpine base runs busybox ash,
# which does support it (verified against the actual image).
# shellcheck disable=SC3040
set -o pipefail

# Sourced, not inherited: crond gives a job almost no environment. This also restores PATH, which
# crond sets to a value that excludes /usr/local/bin — where pg_dump lives.
# shellcheck disable=SC1091  # written by entrypoint.sh at container start
. /etc/backup.env
umask 077

export PATH PGHOST PGPORT PGUSER
PGPASSWORD="$(cat "$PASSWORD_FILE")"
export PGPASSWORD

log() { echo "[pg-backup] $(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
dir="${BACKUP_DIR}/${timestamp}"
mkdir -p "$BACKUP_DIR"
exec 9> "$BACKUP_DIR/.backup.lock"
flock -n 9 || { log 'ERROR: another backup is running'; exit 1; }
mkdir "$dir" || { log "ERROR: backup run $timestamp already exists"; exit 1; }
failed=0

log "backing up cluster at ${PGUSER}@${PGHOST}:${PGPORT} → ${dir}"

# Every file is written as .partial and renamed on success, so a crash never leaves a truncated
# file that looks restorable.
if pg_dumpall --globals-only | gzip -9 > "${dir}/globals.sql.gz.partial"; then
  mv "${dir}/globals.sql.gz.partial" "${dir}/globals.sql.gz"
else
  log "ERROR: globals dump failed"
  rm -f "${dir}/globals.sql.gz.partial"
  failed=1
fi

# Every tenant database. `postgres` is the maintenance database and holds nothing of ours.
if ! dbs="$(psql -X -At -d postgres -c \
    "SELECT datname FROM pg_database
      WHERE NOT datistemplate AND datallowconn AND datname <> 'postgres'
      ORDER BY datname")"; then
  log "ERROR: cannot list databases — backup run ${timestamp} is incomplete"
  exit 1
fi

# One failing database must not cost every other tenant its backup: keep going, fail at the end.
for db in $dbs; do
  out="${dir}/${db}.dump"
  # Custom format is already compressed, and is what pg_restore needs for --clean/--single-transaction.
  if pg_dump --format=custom --dbname="$db" --file="${out}.partial"; then
    mv "${out}.partial" "$out"
    log "  ${db}: $(wc -c < "$out") bytes"
  else
    log "ERROR: dump of ${db} failed"
    rm -f "${out}.partial"
    failed=1
  fi
done

# Sweep up .partial files abandoned by an earlier crash. Safe on a failed run too: this run's own
# partials were already removed above.
find "$BACKUP_DIR" -type f -name '*.partial' -mtime +1 -print -delete

if [ "$failed" -ne 0 ]; then
  # Never prune after a failure: a database that keeps failing must not age out its last good copy.
  log "ERROR: backup run ${timestamp} is incomplete; pruning skipped"
  exit 1
fi
printf '%s\n' "$timestamp" > "${dir}/complete.partial"
mv "${dir}/complete.partial" "${dir}/complete"

log "pruning runs older than ${RETENTION_DAYS} days"
find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -mmin "+$((RETENTION_DAYS * 1440))" -print -exec rm -rf {} \;
# Cluster-wide dumps from before the per-database layout. Remove once they have all aged out.
find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.sql.gz' -mmin "+$((RETENTION_DAYS * 1440))" -print -delete
log "done"
