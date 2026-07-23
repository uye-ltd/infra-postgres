#!/bin/bash
# Post-deploy hook called by infra-runner's deployer each poll cycle (RUN=always, BLOCKING=false).
# Idempotently syncs every postgres/roles/*.sql file into the running cluster, taking each role's
# password from Vault. Also runnable by hand: `make apply-roles`.
#
# Required env (all present in the deployer's environment): VAULT_TOKEN, POSTGRES_COMPOSE_DIR
# Optional env: VAULT_ADDR, VAULT_NET, POSTGRES_NET, GITHUB_ORG, VAULT_IMAGE, PSQL_IMAGE
#
# Two throwaway containers per role, because `docker run` attaches to exactly one network and
# Vault and Postgres live on different ones:
#   1. on vault-net    → read the password
#   2. on postgres-net → apply the SQL
set -euo pipefail

: "${VAULT_TOKEN:?VAULT_TOKEN is required}"
: "${POSTGRES_COMPOSE_DIR:?POSTGRES_COMPOSE_DIR is required (host path to the infra-postgres checkout)}"

VAULT_ADDR="${VAULT_ADDR:-http://vault:8200}"
VAULT_NET="${VAULT_NET:-vault-net}"
POSTGRES_NET="${POSTGRES_NET:-postgres-net}"
VAULT_IMAGE="${VAULT_IMAGE:-hashicorp/vault:1.19}"
PSQL_IMAGE="${PSQL_IMAGE:-ghcr.io/${GITHUB_ORG:-uye-ltd}/postgres:latest}"
SUPERUSER="${POSTGRES_USER:-postgres}"
export VAULT_ADDR VAULT_TOKEN

# This script runs inside the deployer, where the repo is mounted read-only at /workspace-postgres.
# Roles are ENUMERATED through that container-side path...
CONTAINER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROLES_DIR="${CONTAINER_ROOT}/postgres/roles"
# ...but BIND-MOUNTED from the host path, because `docker run -v` is resolved by the daemon on the
# host, not inside this container. Same reasoning as infra-vault's apply-policies.sh.
HOST_ROLES_DIR="${POSTGRES_COMPOSE_DIR}/postgres/roles"

# app-example.sql is a template, not a real tenant: it has no secret in Vault and applying it
# would create a stray app_example database on every server.
SKIP_ROLES="${SKIP_ROLES:-app-example}"

log()  { echo "[apply-roles] $*"; }
warn() { echo "[apply-roles] WARNING: $*" >&2; }

# vault_password <kv-path> — echoes the password, or returns non-zero if the path is absent.
vault_password() {
  docker run --rm --network "$VAULT_NET" \
    -e VAULT_ADDR -e VAULT_TOKEN \
    --entrypoint vault \
    "$VAULT_IMAGE" kv get -field=password "$1" 2>/dev/null
}

[ -d "$ROLES_DIR" ] || { log "no roles directory at $ROLES_DIR — nothing to do"; exit 0; }

SUPERUSER_PASSWORD="$(vault_password "secret/postgres/superuser")" || {
  warn "cannot read secret/postgres/superuser — Vault may be sealed or unreachable"
  exit 1
}

shopt -s nullglob
failed=0
applied=0

for sql in "$ROLES_DIR"/*.sql; do
  app="$(basename "$sql" .sql)"

  case " $SKIP_ROLES " in
    *" $app "*) log "skipping template: $app"; continue ;;
  esac

  if ! role_password="$(vault_password "secret/postgres/roles/${app}")"; then
    warn "no password at secret/postgres/roles/${app} — skipping ${app} (create it with scripts/new-app-role.sh)"
    failed=1
    continue
  fi

  log "applying ${app}"
  # Passwords go in as environment variables, never as argv: `-v app_password=...` would expose
  # them in the host's process list. The SQL picks APP_PASSWORD up with psql's \getenv.
  if docker run --rm --network "$POSTGRES_NET" \
      -e PGPASSWORD="$SUPERUSER_PASSWORD" \
      -e APP_PASSWORD="$role_password" \
      -v "${HOST_ROLES_DIR}:/roles:ro" \
      --entrypoint psql \
      "$PSQL_IMAGE" \
      -v ON_ERROR_STOP=1 \
      -h postgres -U "$SUPERUSER" -d postgres \
      -f "/roles/${app}.sql"; then
    applied=$((applied + 1))
  else
    warn "failed to apply ${app}"
    failed=1
  fi
done

log "applied ${applied} role(s)"
[ "$failed" -eq 0 ] || { warn "one or more roles failed"; exit 1; }
