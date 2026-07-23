#!/bin/sh
# Fetch the Postgres superuser password from Vault and write it to the shared secrets volume.
#
# Runs once, before `postgres` starts (compose gates on service_completed_successfully). The
# deployer recreates `postgres` with --no-deps, so this never re-runs on a deploy; the password
# file simply persists in the named volume. That is safe because POSTGRES_PASSWORD_FILE is only
# consumed by initdb on the very first boot.
set -eu

VAULT_ADDR="${VAULT_ADDR:-http://vault:8200}"
export VAULT_ADDR

: "${VAULT_ROLE_ID:?VAULT_ROLE_ID is required (see docker/.env.example)}"
: "${VAULT_SECRET_ID:?VAULT_SECRET_ID is required (see docker/.env.example)}"

VAULT_SECRET_PATH="${VAULT_SECRET_PATH:-secret/postgres/superuser}"
OUT="${OUT:-/run/secrets/superuser_password}"
# uid:gid of the postgres user inside the official postgres image. The file is chowned to it so
# the server — which drops to that user via gosu before reading POSTGRES_PASSWORD_FILE — can
# open it while it stays unreadable to everyone else.
POSTGRES_UID="${POSTGRES_UID:-999}"
POSTGRES_GID="${POSTGRES_GID:-999}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"

log() { echo "[postgres-init] $*"; }

if [ -s "$OUT" ] && [ "${FORCE_REFRESH:-0}" != "1" ]; then
  log "secret already present at $OUT — nothing to do (set FORCE_REFRESH=1 to overwrite)"
  exit 0
fi

# `vault status` exits 0 only when Vault is initialised AND unsealed; 2 means sealed, 1 means
# unreachable. Both are transient at boot, so poll until it is genuinely usable.
log "waiting for an unsealed Vault at $VAULT_ADDR (timeout ${WAIT_TIMEOUT}s)..."
elapsed=0
until vault status >/dev/null 2>&1; do
  if [ "$elapsed" -ge "$WAIT_TIMEOUT" ]; then
    log "ERROR: Vault did not become available and unsealed within ${WAIT_TIMEOUT}s"
    exit 1
  fi
  sleep 3
  elapsed=$((elapsed + 3))
done
log "Vault is up"

log "authenticating with AppRole..."
VAULT_TOKEN="$(vault write -field=token auth/approle/login \
  role_id="$VAULT_ROLE_ID" \
  secret_id="$VAULT_SECRET_ID")"
export VAULT_TOKEN

log "reading $VAULT_SECRET_PATH..."
password="$(vault kv get -field=password "$VAULT_SECRET_PATH")"
[ -n "$password" ] || { log "ERROR: $VAULT_SECRET_PATH has an empty 'password' field"; exit 1; }

mkdir -p "$(dirname "$OUT")"
umask 077
# Write-then-rename so `postgres` can never observe a half-written file.
printf '%s' "$password" > "${OUT}.tmp"
chown "${POSTGRES_UID}:${POSTGRES_GID}" "${OUT}.tmp"
chmod 0400 "${OUT}.tmp"
mv "${OUT}.tmp" "$OUT"

log "wrote superuser password to $OUT"
