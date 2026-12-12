#!/usr/bin/env bash
# Provision every tenant against the local Compose stack (local development equivalent of the
# Ansible executor's tenant job).
# Passwords come from docker/.env, are never passed in Docker argv or container configuration.
set -euo pipefail

: "${POSTGRES_COMPOSE_DIR:?POSTGRES_COMPOSE_DIR is the host checkout path}"
POSTGRES_NET="${POSTGRES_NET:-postgres-net}"
PSQL_IMAGE="${PSQL_IMAGE:-ghcr.io/${GITHUB_ORG:-uye-ltd}/postgres:latest}"
SUPERUSER="${POSTGRES_USER:-postgres}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TENANTS_DIR="$ROOT/postgres/tenants"
HOST_SQL_DIR="$POSTGRES_COMPOSE_DIR/postgres"

# shellcheck source=scripts/lib/tenants.sh
. "$ROOT/scripts/lib/tenants.sh"
# shellcheck source=scripts/lib/secrets.sh
. "$ROOT/scripts/lib/secrets.sh"

log() { echo "[apply-tenants] $*"; }
warn() { echo "[apply-tenants] WARNING: $*" >&2; }

shopt -s nullglob
confs=("$TENANTS_DIR"/*.conf)
keys=(POSTGRES_PASSWORD)
for conf in "${confs[@]}"; do
  tenant_load "$conf" || exit 1
  keys+=("$(tenant_secret_key "$TENANT_APP" owner)" "$(tenant_secret_key "$TENANT_APP" app)")
done
load_passwords "$ROOT/docker/.env" "${keys[@]}"

# Send three passwords through stdin. Docker inspect sees neither password nor a secret env var.
# PSQL_IMAGE defaults to the latest image; override it for a locally built one.
run_psql() {
  local owner_password="$1" app_password="$2"
  shift 2
  printf '%s\n%s\n%s\n' "${PASSWORDS[POSTGRES_PASSWORD]}" "$owner_password" "$app_password" |
    docker run --rm -i --pull=never --network "$POSTGRES_NET" \
      -v "$HOST_SQL_DIR:/sql:ro" --entrypoint /bin/sh "$PSQL_IMAGE" \
      -ec 'IFS= read -r PGPASSWORD; IFS= read -r OWNER_PASSWORD; IFS= read -r APP_PASSWORD; export PGPASSWORD OWNER_PASSWORD APP_PASSWORD; exec psql "$@"' \
      sh "$@"
}

# Even with zero tenants, a bad superuser secret or an unavailable server must be observable.
run_psql x x -X -q -At -v ON_ERROR_STOP=1 -h postgres -U "$SUPERUSER" -d postgres -c 'SELECT 1' |
  grep -qx 1 || { warn 'authenticated readiness check failed'; exit 1; }

for conf in "${confs[@]}"; do
  tenant_load "$conf"
  owner_key="$(tenant_secret_key "$TENANT_APP" owner)"
  app_key="$(tenant_secret_key "$TENANT_APP" app)"
  log "applying $TENANT_APP (db $TENANT_DB)"
  run_psql "${PASSWORDS[$owner_key]}" "${PASSWORDS[$app_key]}" \
    -X -q -v ON_ERROR_STOP=1 -h postgres -U "$SUPERUSER" -d postgres \
    "${TENANT_PSQL_VARS[@]}" -f /sql/tenant.sql || exit 1
done
log "applied ${#confs[@]} tenant(s)"
