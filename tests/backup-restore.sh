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

echo "backup and single-tenant restore round-trip ok"
