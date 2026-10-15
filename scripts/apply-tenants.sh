#!/usr/bin/env bash
# Post-deploy hook called by infra-runner's deployer each poll cycle (RUN=always, BLOCKING=false).
# Idempotently provisions every postgres/tenants/<app>.conf into the running cluster through the
# single postgres/tenant.sql template, taking the role passwords from Vault. Also runnable by
# hand: `make apply-tenants`.
#
# Required env (all present in the deployer's environment): VAULT_TOKEN, POSTGRES_COMPOSE_DIR
# Optional env: VAULT_ADDR, VAULT_NET, POSTGRES_NET, GITHUB_ORG, VAULT_IMAGE, PSQL_IMAGE
#
# Throwaway containers, because `docker run` attaches to exactly one network and Vault and
# Postgres live on different ones:
#   1. ONE container on vault-net reads every password this cycle needs, in a single batch
#   2. one container per tenant on postgres-net applies tenant.sql, so failures stay separate
set -euo pipefail

: "${VAULT_TOKEN:?VAULT_TOKEN is required}"
: "${POSTGRES_COMPOSE_DIR:?POSTGRES_COMPOSE_DIR is required (host path to the infra-postgres checkout)}"

VAULT_ADDR="${VAULT_ADDR:-http://vault:8200}"
VAULT_NET="${VAULT_NET:-vault-net}"
POSTGRES_NET="${POSTGRES_NET:-postgres-net}"
VAULT_IMAGE="${VAULT_IMAGE:-hashicorp/vault:1.19}"
PSQL_IMAGE="${PSQL_IMAGE:-ghcr.io/${GITHUB_ORG:-uye-ltd}/postgres:latest}"
SUPERUSER="${POSTGRES_USER:-postgres}"
SUPERUSER_VAULT_PATH="secret/postgres/superuser"
export VAULT_ADDR VAULT_TOKEN

# This script runs inside the deployer, where the repo is mounted read-only at /workspace-postgres.
# Tenants are ENUMERATED through that container-side path...
CONTAINER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TENANTS_DIR="${CONTAINER_ROOT}/postgres/tenants"
# ...but tenant.sql is BIND-MOUNTED from the host path, because `docker run -v` is resolved by the
# daemon on the host, not inside this container. Same reasoning as infra-vault's apply-policies.sh.
HOST_SQL_DIR="${POSTGRES_COMPOSE_DIR}/postgres"

# shellcheck source=scripts/lib/tenants.sh
. "${CONTAINER_ROOT}/scripts/lib/tenants.sh"

log()  { echo "[apply-tenants] $*"; }
warn() { echo "[apply-tenants] WARNING: $*" >&2; }

shopt -s nullglob
confs=("$TENANTS_DIR"/*.conf)
[ "${#confs[@]}" -gt 0 ] || { log "no tenants in $TENANTS_DIR — nothing to do"; exit 0; }

failed=0

# Validate every descriptor up front and collect the Vault paths the cycle needs.
tenants=()
paths=("$SUPERUSER_VAULT_PATH")
for conf in "${confs[@]}"; do
  if ! tenant_load "$conf"; then
    warn "skipping invalid descriptor $(basename "$conf")"
    failed=1
    continue
  fi
  tenants+=("$conf")
  paths+=("$(tenant_vault_path "$TENANT_APP" owner)" "$(tenant_vault_path "$TENANT_APP" app)")
done

# One Vault container for the whole cycle, rather than one per secret: this runs every 60s.
# Prints `path<TAB>password` per line, with an empty password for a path that cannot be read.
# The script travels on stdin, the paths as positional arguments — no secret ever touches argv.
if ! secrets="$(docker run --rm -i --network "$VAULT_NET" \
    -e VAULT_ADDR -e VAULT_TOKEN \
    --entrypoint /bin/sh \
    "$VAULT_IMAGE" -s -- "${paths[@]}" <<'EOF'
for p in "$@"; do
  v="$(vault kv get -field=password "$p" 2>/dev/null)" || v=""
  printf '%s\t%s\n' "$p" "$v"
done
EOF
)"; then
  warn "could not run the Vault reader on ${VAULT_NET} — is Vault up?"
  exit 1
fi

declare -A SECRET=()
while IFS=$'\t' read -r path value; do
  SECRET["$path"]="$value"
done <<< "$secrets"

[ -n "${SECRET[$SUPERUSER_VAULT_PATH]:-}" ] || {
  warn "cannot read ${SUPERUSER_VAULT_PATH} — Vault may be sealed, or the token lacks access"
  exit 1
}

applied=0
for conf in "${tenants[@]}"; do
  tenant_load "$conf"
  owner_path="$(tenant_vault_path "$TENANT_APP" owner)"
  app_path="$(tenant_vault_path "$TENANT_APP" app)"

  if [ -z "${SECRET[$owner_path]:-}" ] || [ -z "${SECRET[$app_path]:-}" ]; then
    warn "missing password at ${owner_path} or ${app_path} — skipping ${TENANT_APP} (create them with: make new-tenant APP=${TENANT_APP})"
    failed=1
    continue
  fi

  log "applying ${TENANT_APP} (db ${TENANT_DB})"
  # Passwords reach the container as environment variables passed BY NAME (`-e VAR`), so they
  # never appear in argv — neither docker's on the host nor psql's in the container.
  if PGPASSWORD="${SECRET[$SUPERUSER_VAULT_PATH]}" \
     OWNER_PASSWORD="${SECRET[$owner_path]}" \
     APP_PASSWORD="${SECRET[$app_path]}" \
     docker run --rm --network "$POSTGRES_NET" \
      -e PGPASSWORD -e OWNER_PASSWORD -e APP_PASSWORD \
      -v "${HOST_SQL_DIR}:/sql:ro" \
      --entrypoint psql \
      "$PSQL_IMAGE" \
      -X -q -v ON_ERROR_STOP=1 \
      -h postgres -U "$SUPERUSER" -d postgres \
      "${TENANT_PSQL_VARS[@]}" \
      -f /sql/tenant.sql; then
    applied=$((applied + 1))
  else
    warn "failed to apply ${TENANT_APP}"
    failed=1
  fi
done

log "applied ${applied} of ${#confs[@]} tenant(s)"
[ "$failed" -eq 0 ] || { warn "one or more tenants failed"; exit 1; }
