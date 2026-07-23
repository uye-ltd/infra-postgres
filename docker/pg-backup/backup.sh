#!/bin/sh
# Take one compressed cluster-wide dump, then prune anything past the retention horizon.
# Invoked by crond (with an almost empty environment) and by `make backup`.
set -eu
# Without pipefail a pg_dumpall failure is masked by gzip's exit 0, and we would happily rename a
# truncated dump into place. shellcheck flags this as non-POSIX; the alpine base runs busybox ash,
# which does support it (verified against the actual image).
# shellcheck disable=SC3040
set -o pipefail

# Sourced, not inherited: crond gives a job almost no environment. This also restores PATH, which
# crond sets to a value that excludes /usr/local/bin — where pg_dumpall lives.
# shellcheck disable=SC1091  # written by entrypoint.sh at container start
. /etc/backup.env

export PATH PGHOST PGPORT PGUSER
PGPASSWORD="$(cat "$PASSWORD_FILE")"
export PGPASSWORD

log() { echo "[pg-backup] $(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
out="${BACKUP_DIR}/uye-${timestamp}.sql.gz"
tmp="${out}.partial"

log "dumping cluster from ${PGUSER}@${PGHOST}:${PGPORT} → ${out}"

# --clean --if-exists makes the dump replayable into a non-empty cluster.
# Write to .partial and rename, so a crash never leaves a truncated file that looks restorable.
if ! pg_dumpall --clean --if-exists | gzip -9 > "$tmp"; then
  log "ERROR: dump failed"
  rm -f "$tmp"
  exit 1
fi
mv "$tmp" "$out"
log "wrote $(wc -c < "$out") bytes"

log "pruning dumps older than ${RETENTION_DAYS} days"
find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.sql.gz' -mtime "+${RETENTION_DAYS}" -print -delete
# Sweep up .partial files abandoned by an earlier crash.
find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.partial' -mtime +1 -print -delete

log "done"
