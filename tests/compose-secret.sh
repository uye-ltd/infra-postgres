#!/usr/bin/env bash
# Exercise Compose secrets, tenant provisioning and restore on a disposable local project.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
project="infra-postgres-ci-${GITHUB_RUN_ID:-$$}"
POSTGRES_PASSWORD="$(printf '%064d' 1)"
export POSTGRES_PORT=55433 POSTGRES_TAG=ci PG_BACKUP_TAG=ci PGBOUNCER_TAG=ci
export POSTGRES_NET="${project}-net"
compose=(docker compose -p "$project" --profile pooling -f "$root/docker/docker-compose.yml")

override=''
if [[ -n "${PGBOUNCER_TEST_PYTHON:-}" ]]; then
  override="$(mktemp)"
  cat > "$override" <<'YAML'
services:
  pgbouncer:
    ports:
      - "127.0.0.1::6432"
YAML
  compose+=(-f "$override")
fi

cleanup() {
  rm -f "$root/docker/.env" "$root/postgres/tenants/ci-alpha.conf"
  "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  if [[ -n "$override" ]]; then rm -f "$override"; fi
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
printf 'EXTENSIONS="vector"\nCONNECTION_LIMIT=20\n' > "$root/postgres/tenants/ci-alpha.conf"

"${compose[@]}" build postgres postgres-backup pgbouncer
"${compose[@]}" up -d --wait --no-build postgres postgres-backup

id="$("${compose[@]}" ps -q postgres)"
postgres_env="$(docker inspect "$id" --format '{{json .Config.Env}}')"
if [[ "$postgres_env" == *"$POSTGRES_PASSWORD"* ]]; then
  echo 'superuser password leaked into container environment' >&2; exit 1
fi
postgres_mounts="$(docker inspect "$id" --format '{{json .Mounts}}')"
if [[ "$postgres_mounts" == *'"Type":"bind"'* ]]; then
  echo 'postgres has a host bind mount' >&2; exit 1
fi
# shellcheck disable=SC2016 # Expanded inside the container.
"${compose[@]}" exec -T postgres sh -ec \
  'PGPASSWORD=$(cat /run/secrets/superuser_password) psql -X -At -h 127.0.0.1 -U postgres -d postgres -c "SELECT 1"' \
  | grep -x 1 >/dev/null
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
  -c "SELECT 1 FROM pg_database WHERE datname='ci_alpha'" | grep -x 1 >/dev/null
"${compose[@]}" exec -T postgres psql -X -U postgres -d ci_alpha \
  -c "SET ROLE ci_alpha_owner; CREATE TABLE secret_check (value text); INSERT INTO secret_check VALUES ('before');" >/dev/null
"${compose[@]}" exec -T postgres-backup env -i /bin/sh /backup.sh
"${compose[@]}" exec -T postgres-backup sh -ec \
  'test -s /backups/*/ci_alpha.dump && test -s /backups/*/complete'
"${compose[@]}" exec -T postgres psql -X -U postgres -d ci_alpha \
  -c "UPDATE secret_check SET value='after'" >/dev/null
"${compose[@]}" exec -T postgres-backup /restore.sh ci_alpha latest
"${compose[@]}" exec -T postgres psql -X -At -U postgres -d ci_alpha \
  -c 'SELECT value FROM secret_check' | grep -x before >/dev/null
auth="$("$root/scripts/pgbouncer-auth.sh" && printf _)"
PGBOUNCER_AUTH="${auth%_}" "${compose[@]}" up -d --wait --no-build --no-deps pgbouncer
"${compose[@]}" exec -T pgbouncer check-tenants --reload
app_password="$(printf '%064d' 3)"
pooler_id="$("${compose[@]}" ps -q pgbouncer)"
pooler_env="$(docker inspect "$pooler_id" --format '{{json .Config.Env}}')"
if [[ "$pooler_env" == *"$app_password"* ]]; then
  echo 'app password leaked into the PgBouncer container environment' >&2; exit 1
fi
pool_psql() {
  # shellcheck disable=SC2016 # Expanded inside the container.
  printf '%s\n' "$1" | "${compose[@]}" exec -T pgbouncer /bin/sh -ec \
    'IFS= read -r PGPASSWORD; export PGPASSWORD; exec psql -XwqAt -v ON_ERROR_STOP=1 -h 127.0.0.1 -p 6432 "$@"' sh "${@:2}"
}
pool_psql "$app_password" -U ci_alpha_app -d ci_alpha \
  -c "INSERT INTO secret_check VALUES ('pooled'); SELECT current_user" | grep -x ci_alpha_app >/dev/null
if pool_psql "$POSTGRES_PASSWORD" -U postgres -d ci_alpha -c 'SELECT 1'; then
  echo 'superuser was admitted by PgBouncer' >&2; exit 1
fi
if pool_psql "$(printf '%064d' 2)" -U ci_alpha_owner -d ci_alpha -c 'SELECT 1'; then
  echo 'tenant owner was admitted by PgBouncer' >&2; exit 1
fi
if pool_psql "$app_password" -U ci_alpha_app -d proxy_service -c 'SELECT 1'; then
  echo 'PgBouncer allowed a cross-tenant connection' >&2; exit 1
fi
if [[ -n "${PGBOUNCER_TEST_PYTHON:-}" ]]; then
  endpoint="$("${compose[@]}" port pgbouncer 6432)"
  printf '%s\n' "$app_password" | "$PGBOUNCER_TEST_PYTHON" "$root/tests/pgbouncer-drivers.py" "${endpoint##*:}"
fi
new_password="$(printf '%064d' 6)"
python3 - "$root/docker/.env" <<'PYTHON'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
path.write_text(re.sub(r"(?m)^TENANT_CI_ALPHA_APP_PASSWORD=.*$", f"TENANT_CI_ALPHA_APP_PASSWORD={6:064d}", path.read_text()))
PYTHON
"$root/scripts/apply-tenants.sh"
auth="$("$root/scripts/pgbouncer-auth.sh" && printf _)"
PGBOUNCER_AUTH="${auth%_}" "${compose[@]}" up -d --wait --no-build --no-deps --force-recreate pgbouncer
pool_psql "$new_password" -U ci_alpha_app -d ci_alpha -c 'SELECT 1' | grep -x 1 >/dev/null
if pool_psql "$app_password" -U ci_alpha_app -d ci_alpha -c 'SELECT 1'; then
  echo 'previous app secret was accepted after rotation' >&2; exit 1
fi
echo 'Compose secrets, tenant provisioning, PgBouncer, and backup/restore work locally'
