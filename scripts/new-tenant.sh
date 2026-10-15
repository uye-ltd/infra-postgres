#!/usr/bin/env bash
# Register a new tenant: write its postgres/tenants/<app>.conf, store random passwords for its two
# roles in Vault, and print what the service repo needs to connect.
#
# Usage: VAULT_TOKEN=<admin-token> ./scripts/new-tenant.sh <app-name> [extension ...]
#    or: VAULT_TOKEN=<admin-token> make new-tenant APP=<app-name> EXTENSIONS="vector"
#
# Run this by hand, from a machine that can reach Vault. It only writes the descriptor and the
# secrets; the deployer's apply-tenants.sh hook creates the database and roles on its next poll
# cycle (or run `make apply-tenants` to do it now).
#
# Writing to Vault needs more than the `ops` policy, which is read-only on secret/* — use an
# admin token.
set -euo pipefail

APP_NAME="${1:-}"
[ -n "$APP_NAME" ] || { echo "Usage: $0 <app-name> [extension ...]"; exit 1; }
shift
EXTENSIONS="$*"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/tenants.sh
. "${REPO_ROOT}/scripts/lib/tenants.sh"

tenant_validate_name "$APP_NAME" || exit 1

: "${VAULT_TOKEN:?VAULT_TOKEN is required (use an admin token — ops is read-only on secret/*)}"
VAULT_ADDR="${VAULT_ADDR:-http://127.0.0.1:8200}"
export VAULT_ADDR VAULT_TOKEN

CONF="${REPO_ROOT}/postgres/tenants/${APP_NAME}.conf"

GREEN='\033[0;32m'; BOLD='\033[1m'; NC='\033[0m'
step() { echo -e "${GREEN}==>${NC} $*"; }
box()  { echo -e "${BOLD}$*${NC}"; }

if command -v vault &>/dev/null; then
  vault_cmd() { vault "$@"; }
else
  command -v docker &>/dev/null || { echo "Error: neither 'vault' CLI nor 'docker' found."; exit 1; }
  step "vault CLI not found — using 'docker exec vault vault'"
  vault_cmd() { docker exec -i -e VAULT_ADDR -e VAULT_TOKEN vault vault "$@"; }
fi

if [ -f "$CONF" ]; then
  step "postgres/tenants/${APP_NAME}.conf already exists — leaving it untouched"
else
  step "Writing postgres/tenants/${APP_NAME}.conf"
  cat > "$CONF" <<EOF
# Tenant ${APP_NAME}: database ${APP_NAME//-/_}, roles ${APP_NAME//-/_}_owner / ${APP_NAME//-/_}_app.
# Schema, migrations and per-database settings live in the ${APP_NAME} repo — see
# docs/tenant-contract.md. Only the boundary is declared here.
EXTENSIONS="${EXTENSIONS}"
CONNECTION_LIMIT=${TENANT_DEFAULT_CONNECTION_LIMIT}
EOF
fi
# Catch a bad extension list or a hand-edited file before it reaches the deployer.
tenant_load "$CONF"

# Reuse existing secrets rather than silently rotating a live service's passwords.
for kind in owner app; do
  path="$(tenant_vault_path "$APP_NAME" "$kind")"
  if vault_cmd kv get -field=password "$path" >/dev/null 2>&1; then
    step "Vault already holds ${path} — reusing it"
  else
    step "Writing a new random password to ${path}"
    # Passed on stdin, not argv, so it stays out of the process list.
    openssl rand -base64 48 | tr -d '/+=\n' | head -c 40 \
      | vault_cmd kv put "$path" password=- >/dev/null
  fi
done

echo ""
box "================================================================"
box "  Tenant staged: ${APP_NAME}"
box "================================================================"
echo ""
echo "  Database      : ${TENANT_DB}"
echo "  Extensions    : ${TENANT_EXTENSIONS:-<none>}"
echo "  Owner role    : ${TENANT_DB}_owner   $(tenant_vault_path "$APP_NAME" owner)   (migrations)"
echo "  Runtime role  : ${TENANT_DB}_app     $(tenant_vault_path "$APP_NAME" app)   (the service)"
echo ""
echo "  DSNs (from a container on postgres-net):"
echo "    postgresql://${TENANT_DB}_owner:<password>@postgres:5432/${TENANT_DB}"
echo "    postgresql://${TENANT_DB}_app:<password>@postgres:5432/${TENANT_DB}"
echo ""
echo "  Vault policy for the service's AppRole (in infra-vault):"
echo "    path \"secret/data/postgres/tenants/${APP_NAME}/*\" { capabilities = [\"read\"] }"
echo "  Narrow it to .../${APP_NAME}/app if migrations run under a separate identity."
echo ""
echo "  Next steps:"
echo "    1. Review and commit postgres/tenants/${APP_NAME}.conf, push to main. The deployer"
echo "       provisions it within one poll cycle of the on-server checkout cron."
echo "       To apply immediately on this machine: make apply-tenants"
echo "    2. In the ${APP_NAME} repo, follow docs/tenant-contract.md."
echo ""
