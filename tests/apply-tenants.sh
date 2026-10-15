#!/usr/bin/env bash
# Apply postgres/tenant.sql for two synthetic tenants plus every real postgres/tenants/*.conf,
# TWICE. The deployer re-applies tenants on every poll cycle, so the second pass is what proves
# idempotence.
#
#   ci-alpha  EXTENSIONS="vector"   used by tenant-isolation.sh and backup-restore.sh
#   ci-beta   no extensions         the "other tenant" that ci-alpha must not reach
#
# Env: libpq connection as a superuser (PGHOST, PGUSER, PGPASSWORD, ...), plus OWNER_PASSWORD and
# APP_PASSWORD, which every tenant shares here.
set -euo pipefail

: "${OWNER_PASSWORD:?OWNER_PASSWORD is required}"
: "${APP_PASSWORD:?APP_PASSWORD is required}"
export OWNER_PASSWORD APP_PASSWORD

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/tenants.sh
. "${ROOT}/scripts/lib/tenants.sh"

synthetic="$(mktemp -d)"
trap 'rm -rf "$synthetic"' EXIT
printf 'EXTENSIONS="vector"\n' > "${synthetic}/ci-alpha.conf"
printf '# no extensions, tighter limit\nCONNECTION_LIMIT=5\n' > "${synthetic}/ci-beta.conf"

shopt -s nullglob
for pass in 1 2; do
  echo "--- pass ${pass}"
  for conf in "$synthetic"/*.conf "$ROOT"/postgres/tenants/*.conf; do
    tenant_load "$conf"
    echo "applying ${TENANT_APP}"
    psql -X -q -v ON_ERROR_STOP=1 -d postgres "${TENANT_PSQL_VARS[@]}" -f "${ROOT}/postgres/tenant.sql"
  done
done
echo "all tenants applied twice — idempotent"
