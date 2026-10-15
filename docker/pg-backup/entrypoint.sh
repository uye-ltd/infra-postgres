#!/bin/sh
# Install a crontab from $BACKUP_CRON and hand off to busybox crond in the foreground.
#
# With arguments, write the environment file and exec them instead of crond — e.g.
# `docker run ... pg-backup env -i /bin/sh /backup.sh` for a one-off run (that is how CI tests
# the scheduled path, with crond's empty environment).
set -eu

BACKUP_CRON="${BACKUP_CRON:-0 3 * * *}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"
BACKUP_ON_START="${BACKUP_ON_START:-0}"

log() { echo "[pg-backup] $*"; }

# busybox crond does not reliably honour `VAR=value` lines in a crontab, and it hands the job a
# nearly empty environment either way. So the settings are frozen into a file that backup.sh
# sources, rather than being inherited.
#
# PATH is captured for the same reason, and it is not optional: crond runs jobs with
# PATH=/sbin:/usr/sbin:/bin:/usr/bin, which does NOT include the /usr/local/bin where the
# postgres image puts pg_dumpall. Without this, a manual `docker exec /backup.sh` succeeds while
# every scheduled backup dies with "pg_dumpall: not found".
cat > /etc/backup.env <<EOF
PATH='${PATH}'
PGHOST='${PGHOST:-postgres}'
PGPORT='${PGPORT:-5432}'
PGUSER='${PGUSER:-postgres}'
RETENTION_DAYS='${RETENTION_DAYS}'
PASSWORD_FILE='${PASSWORD_FILE:-/run/secrets/superuser_password}'
BACKUP_DIR='${BACKUP_DIR:-/backups}'
EOF
chmod 0400 /etc/backup.env

mkdir -p /etc/crontabs "${BACKUP_DIR:-/backups}"
# /proc/1/fd/1 is PID 1's stdout — i.e. crond's — so cron job output surfaces in `docker logs`
# instead of vanishing into a mail spool that does not exist.
echo "${BACKUP_CRON} /backup.sh >> /proc/1/fd/1 2>> /proc/1/fd/2" > /etc/crontabs/root
chmod 0600 /etc/crontabs/root

if [ "$#" -gt 0 ]; then
  exec "$@"
fi

log "schedule: ${BACKUP_CRON}"
log "retention: ${RETENTION_DAYS} days"

if [ "$BACKUP_ON_START" = "1" ]; then
  log "BACKUP_ON_START=1 — taking an immediate backup"
  /backup.sh || log "WARNING: startup backup failed; the schedule is unaffected"
fi

# -f foreground, -d 8 log level 8 to stderr.
exec crond -f -d 8
