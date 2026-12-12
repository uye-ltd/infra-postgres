#!/usr/bin/env bash
# Local development setup: generate docker/.env and seed tenant passwords.
# Production secrets are managed by Ansible (infra-ansible/roles/uye_deploy), not by this script.
set -euo pipefail

if ! command -v openssl >/dev/null; then
  echo 'openssl is required' >&2; exit 1;
fi
cd "$(dirname "$0")/.."

umask 077
if [ ! -f docker/.env ]; then
  password="$(openssl rand -hex 32)"
  tmp="$(mktemp docker/.env.XXXXXX)"
  trap 'rm -f "$tmp"' EXIT
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == POSTGRES_PASSWORD= ]]; then
      printf 'POSTGRES_PASSWORD=%s\n' "$password"
    else
      printf '%s\n' "$line"
    fi
  done < docker/.env.example > "$tmp"
  chmod 0600 "$tmp"
  mv "$tmp" docker/.env
  trap - EXIT
fi
# shellcheck source=scripts/lib/secrets.sh
. scripts/lib/secrets.sh
load_passwords docker/.env POSTGRES_PASSWORD

# Seed passwords for tenants that are already described; existing keys remain unchanged.
# shellcheck source=scripts/lib/tenants.sh
. scripts/lib/tenants.sh
shopt -s nullglob
for conf in postgres/tenants/*.conf; do
  tenant_load "$conf"
  scripts/seed-tenant.sh "$TENANT_APP"
done
docker compose -f docker/docker-compose.yml config --quiet

echo 'docker/.env is ready for local development (make build && make up).'
