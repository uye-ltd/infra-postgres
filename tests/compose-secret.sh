#!/usr/bin/env bash
# Exercise Compose secrets, tenant provisioning and restore on a disposable local project.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
project="infra-postgres-ci-${GITHUB_RUN_ID:-$$}"
POSTGRES_PASSWORD="$(printf '%064d' 1)"
export POSTGRES_PORT=55433 POSTGRES_TAG=ci PG_BACKUP_TAG=ci
export POSTGRES_NET="${project}-net"
compose=(docker compose -p "$project" -f "$root/docker/docker-compose.yml")

cleanup() {
  rm -f "$root/docker/.env" "$root/postgres/tenants/ci-alpha.conf"
  "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
}
if [ -e "$root/docker/.env" ] || [ -e "$root/postgres/tenants/ci-alpha.conf" ]; then
  echo 'integration test refuses to overwrite local secrets or tenants' >&2; exit 1;
fi
trap cleanup EXIT
printf 'POSTGRES_PASSWORD=%s\nTENANT_CI_ALPHA_OWNER_PASSWORD=%064d\nTENANT_CI_ALPHA_APP_PASSWORD=%064d\n' \
  "$POSTGRES_PASSWORD" 2 3 > "$root/docker/.env"
# Committed tenants are provisioned too, so each needs throwaway passwords.
for conf in "$root"/postgres/tenants/*.conf; do
  [ -e "$conf" ] || continue
  key="$(basename "$conf" .conf | tr 'a-z-' 'A-Z_')"
  printf 'TENANT_%s_OWNER_PASSWORD=%064d\nTENANT_%s_APP_PASSWORD=%064d\n' "$key" 4 "$key" 5 >> "$root/docker/.env"
done
chmod 0600 "$root/docker/.env"
printf 'EXTENSIONS="vector"\nCONNECTION_LIMIT=5\n' > "$root/postgres/tenants/ci-alpha.conf"

"${compose[@]}" build postgres postgres-backup
"${compose[@]}" up -d --wait --no-build

id="$("${compose[@]}" ps -q postgres)"
if docker inspect "$id" --format '{{json .Config.Env}}' | grep -q "$POSTGRES_PASSWORD"; then
  echo 'superuser password leaked into container environment' >&2; exit 1
fi
if docker inspect "$id" --format '{{json .Mounts}}' | grep -q '"Type":"bind"'; then
  echo 'postgres has a host bind mount' >&2; exit 1
fi
# shellcheck disable=SC2016 # Expanded inside the container.
"${compose[@]}" exec -T postgres sh -ec \
  'PGPASSWORD=$(cat /run/secrets/superuser_password) psql -X -At -h 127.0.0.1 -U postgres -d postgres -c "SELECT 1"' \
  | grep -qx 1
export PSQL_IMAGE=ghcr.io/uye-ltd/postgres:ci POSTGRES_COMPOSE_DIR="$root"
# Most verbose statement logging, so a leaking password statement would certainly be logged.
"${compose[@]}" exec -T postgres psql -X -q -U postgres -d postgres \
  -c "ALTER SYSTEM SET log_statement = 'all'" \
  -c "ALTER SYSTEM SET log_min_duration_statement = 0" \
  -c "SELECT pg_reload_conf()" >/dev/null
sleep 1
"${compose[@]}" exec -T postgres psql -X -q -U postgres -d postgres \
  -c "SELECT 'password-log-control-marker'" >/dev/null
"$root/scripts/apply-tenants.sh"
"$root/scripts/apply-tenants.sh"
# Capture first: grep -q in a pipeline closes early and trips pipefail.
pglog="$("${compose[@]}" logs --no-color postgres 2>&1)"
# Positive control: logging is really on.
if ! grep -F 'password-log-control-marker' <<<"$pglog" >/dev/null; then
  echo 'statement logging not active: control marker missing from Postgres log' >&2; exit 1
fi
for pw in "$(printf '%064d' 2)" "$(printf '%064d' 3)" "$(printf '%064d' 4)" "$(printf '%064d' 5)" "$POSTGRES_PASSWORD"; do
  if grep -F "$pw" <<<"$pglog" >/dev/null; then
    echo 'a role password reached the Postgres log' >&2; exit 1
  fi
done
"${compose[@]}" exec -T postgres psql -X -At -U postgres -d postgres \
  -c "SELECT 1 FROM pg_database WHERE datname='ci_alpha'" | grep -qx 1
"${compose[@]}" exec -T postgres psql -X -U postgres -d ci_alpha \
  -c "SET ROLE ci_alpha_owner; CREATE TABLE secret_check (value text); INSERT INTO secret_check VALUES ('before');" >/dev/null
"${compose[@]}" exec -T postgres-backup env -i /bin/sh /backup.sh
"${compose[@]}" exec -T postgres-backup sh -ec \
  'test -s /backups/*/ci_alpha.dump && test -s /backups/*/complete'
"${compose[@]}" exec -T postgres psql -X -U postgres -d ci_alpha \
  -c "UPDATE secret_check SET value='after'" >/dev/null
"${compose[@]}" exec -T postgres-backup /restore.sh ci_alpha latest
"${compose[@]}" exec -T postgres psql -X -At -U postgres -d ci_alpha \
  -c 'SELECT value FROM secret_check' | grep -qx before
echo 'Compose secrets, tenant provisioning, and backup/restore work locally'
