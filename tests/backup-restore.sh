#!/usr/bin/env bash
# Build the pg-backup image and round-trip one tenant through it:
#   1. take a backup the way crond does — with an EMPTY environment (env -i), which is the
#      regression test for the crond PATH trap
#   2. change the data, restore ci_alpha alone, and check the old data is back, the runtime role
#      can still use it, and ci_beta was not touched
#
# Needs a cluster on which tests/apply-tenants.sh and tests/tenant-isolation.sh have run, and
# docker. The backup container reaches the cluster through BACKUP_TEST_NETWORK / BACKUP_TEST_PGHOST
# / BACKUP_TEST_PGPORT (defaults suit a GitHub Actions service container: host network,
# localhost, $PGPORT).
#
# Env: PGHOST / PGPORT / PGUSER / PGPASSWORD (superuser) for this script's own checks.
set -euo pipefail

: "${PGPASSWORD:?PGPASSWORD (superuser) is required}"
NETWORK="${BACKUP_TEST_NETWORK:-host}"
BACKUP_PGHOST="${BACKUP_TEST_PGHOST:-localhost}"
BACKUP_PGPORT="${BACKUP_TEST_PGPORT:-${PGPORT:-5432}}"
IMAGE="${BACKUP_TEST_IMAGE:-pg-backup:test}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
volume="pg-backup-test-$$"
secrets="$(mktemp -d)"
cleanup() { docker volume rm -f "$volume" >/dev/null 2>&1 || true; rm -rf "$secrets"; }
trap cleanup EXIT

printf '%s' "$PGPASSWORD" > "${secrets}/superuser_password"
chmod 0400 "${secrets}/superuser_password"

sql() { PGOPTIONS="-c client_min_messages=warning" psql -X -q -At -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
backup_container() {
  docker run --rm --network "$NETWORK" \
    -e PGHOST="$BACKUP_PGHOST" -e PGPORT="$BACKUP_PGPORT" -e PGUSER="${PGUSER:-postgres}" \
    -v "${volume}:/backups" \
    -v "${secrets}:/run/secrets:ro" \
    "$IMAGE" "$@"
}

echo "--- building ${IMAGE}"
docker build -q -t "$IMAGE" "${ROOT}/docker/pg-backup" >/dev/null

sql ci_alpha "TRUNCATE items; INSERT INTO items (name) VALUES ('before-backup')"
sql ci_beta  "CREATE TABLE IF NOT EXISTS marker (v text); TRUNCATE marker; INSERT INTO marker VALUES ('beta-before')"

echo "--- backup, with crond's empty environment"
backup_container env -i /bin/sh /backup.sh
backup_container sh -c 'ls -l /backups/*/ && test -s /backups/*/globals.sql.gz && test -s /backups/*/ci_alpha.dump && test -s /backups/*/ci_beta.dump'

sql ci_alpha "TRUNCATE items; INSERT INTO items (name) VALUES ('after-backup')"
sql ci_beta  "INSERT INTO marker VALUES ('beta-after')"

echo "--- restore ci_alpha only"
backup_container /restore.sh ci_alpha latest

got="$(sql ci_alpha "SELECT string_agg(name, ',' ORDER BY name) FROM items")"
[ "$got" = "before-backup" ] || { echo "FAIL ci_alpha after restore: '${got}', want 'before-backup'"; exit 1; }

got="$(PGUSER=ci_alpha_app PGPASSWORD="${APP_PASSWORD:?APP_PASSWORD is required}" \
  sql ci_alpha "INSERT INTO items (name) VALUES ('post-restore') RETURNING name")"
[ "$got" = "post-restore" ] || { echo "FAIL runtime role lost its grants across the restore"; exit 1; }

got="$(sql ci_beta "SELECT count(*) FROM marker WHERE v = 'beta-after'")"
[ "$got" = "1" ] || { echo "FAIL restoring ci_alpha touched ci_beta"; exit 1; }

# Retention: a failed run must keep expired runs (else a persistently failing database eventually
# loses its last good copy); a successful run prunes them. A pg_dump shim inside the container
# fails for ci_beta only. Runs are named by 1 s timestamps, so sleep between them.
echo "--- retention: failed run keeps expired runs, successful run prunes them"
sleep 1
# shellcheck disable=SC2016 # Expanded inside the container.
backup_container sh -c '
  mkdir -p /backups/20000101T000000Z /shim
  touch -d "2000-01-01 00:00:00" /backups/20000101T000000Z
  cat > /shim/pg_dump <<"SHIM"
#!/bin/sh
case "$*" in *--dbname=ci_beta*) echo "shim: forced failure" >&2; exit 1;; esac
exec /usr/local/bin/pg_dump "$@"
SHIM
  chmod +x /shim/pg_dump
  sed -i "s|^PATH=.|&/shim:|" /etc/backup.env
  if env -i /bin/sh /backup.sh; then echo "FAIL: run with a failing dump exited 0"; exit 1; fi
  [ -d /backups/20000101T000000Z ] || { echo "FAIL: failed run pruned an expired run"; exit 1; }
  last="$(ls -d /backups/2* | tail -n 1)"
  [ ! -e "$last/complete" ] || { echo "FAIL: failed run wrote a complete marker"; exit 1; }
  [ -s "$last/ci_alpha.dump" ] && [ ! -e "$last/ci_beta.dump" ] || { echo "FAIL: shim did not isolate ci_beta"; exit 1; }
'
sleep 1
backup_container env -i /bin/sh /backup.sh
backup_container sh -c '[ ! -e /backups/20000101T000000Z ]' || { echo "FAIL: successful run did not prune the expired run"; exit 1; }
echo "retention ok"

echo "backup and single-tenant restore round-trip ok"
