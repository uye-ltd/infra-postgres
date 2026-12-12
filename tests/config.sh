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
chmod 0600 "$tmp/.env"
load_passwords "$tmp/.env" POSTGRES_PASSWORD TENANT_CI_ALPHA_APP_PASSWORD
[ "${PASSWORDS[POSTGRES_PASSWORD]}" = "$password" ]
if load_passwords "$tmp/.env" TENANT_CI_ALPHA_OWNER_PASSWORD 2>/dev/null; then exit 1; fi
printf 'POSTGRES_PASSWORD=%s\n' "$password" >> "$tmp/.env"
if load_passwords "$tmp/.env" POSTGRES_PASSWORD 2>/dev/null; then exit 1; fi
printf 'POSTGRES_PASSWORD=bad\n' > "$tmp/.env"
if load_passwords "$tmp/.env" POSTGRES_PASSWORD 2>/dev/null; then exit 1; fi
[ "$(tenant_secret_key ci-alpha owner)" = TENANT_CI_ALPHA_OWNER_PASSWORD ]
if tenant_validate_name postgres 2>/dev/null; then exit 1; fi

printf 'POSTGRES_PASSWORD=%s\n' "$password" > "$tmp/seed.env"
chmod 0600 "$tmp/seed.env"
POSTGRES_ENV_FILE="$tmp/seed.env" "$root/scripts/seed-tenant.sh" ci-alpha >/dev/null
load_passwords "$tmp/seed.env" POSTGRES_PASSWORD TENANT_CI_ALPHA_OWNER_PASSWORD TENANT_CI_ALPHA_APP_PASSWORD
owner="${PASSWORDS[TENANT_CI_ALPHA_OWNER_PASSWORD]}"
app="${PASSWORDS[TENANT_CI_ALPHA_APP_PASSWORD]}"
POSTGRES_ENV_FILE="$tmp/seed.env" "$root/scripts/seed-tenant.sh" ci-alpha >/dev/null
load_passwords "$tmp/seed.env" POSTGRES_PASSWORD TENANT_CI_ALPHA_OWNER_PASSWORD TENANT_CI_ALPHA_APP_PASSWORD
[ "${PASSWORDS[TENANT_CI_ALPHA_OWNER_PASSWORD]}" = "$owner" ]
[ "${PASSWORDS[TENANT_CI_ALPHA_APP_PASSWORD]}" = "$app" ]
[ "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$tmp/seed.env")" = 0o600 ]
chmod 0640 "$tmp/seed.env"
POSTGRES_ENV_FILE="$tmp/seed.env" "$root/scripts/seed-tenant.sh" ci-beta >/dev/null
[ "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$tmp/seed.env")" = 0o640 ]
chmod 0644 "$tmp/seed.env"
if load_passwords "$tmp/seed.env" POSTGRES_PASSWORD 2>/dev/null; then exit 1; fi

# These are deployment boundaries: Compose is run by the Ansible executor, and only the executor
# may pull/tag an image after cosign verification. `config` needs no Docker daemon.
docker compose --env-file /dev/null -f "$root/docker/docker-compose.yml" config --format json |
  python3 -c '
import json, sys
c = json.load(sys.stdin)
assert c["secrets"]["superuser_password"]["environment"] == "POSTGRES_PASSWORD"
assert set(c["services"]) == {"postgres", "postgres-backup"}
for name, service in c["services"].items():
    assert service["pull_policy"] == "never", name
    assert all(v["type"] != "bind" for v in service.get("volumes", [])), name
'
echo 'secret, tenant, and deploy config checks passed'
