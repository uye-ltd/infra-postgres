#!/usr/bin/env bash
# Secret parser and tenant descriptor failure paths; no Docker daemon required.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/secrets.sh
. "$root/scripts/lib/secrets.sh"
# shellcheck source=scripts/lib/tenants.sh
. "$root/scripts/lib/tenants.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
password="$(printf '%064d' 1)"
printf 'POSTGRES_PASSWORD=%s\nTENANT_CI_ALPHA_APP_PASSWORD=%s\n' "$password" "$password" > "$tmp/.env"
load_passwords "$tmp/.env" POSTGRES_PASSWORD TENANT_CI_ALPHA_APP_PASSWORD
[ "${PASSWORDS[POSTGRES_PASSWORD]}" = "$password" ]
if load_passwords "$tmp/.env" TENANT_CI_ALPHA_OWNER_PASSWORD 2>/dev/null; then exit 1; fi
printf 'POSTGRES_PASSWORD=%s\n' "$password" >> "$tmp/.env"
if load_passwords "$tmp/.env" POSTGRES_PASSWORD 2>/dev/null; then exit 1; fi
printf 'POSTGRES_PASSWORD=bad\n' > "$tmp/.env"
if load_passwords "$tmp/.env" POSTGRES_PASSWORD 2>/dev/null; then exit 1; fi
[ "$(tenant_secret_key ci-alpha owner)" = TENANT_CI_ALPHA_OWNER_PASSWORD ]
if tenant_validate_name postgres 2>/dev/null; then exit 1; fi
echo 'secret and tenant config checks passed'
