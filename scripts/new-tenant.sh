#!/usr/bin/env bash
# Create only the non-secret tenant descriptor. In production, Ansible seeds the passwords
# (infra-ansible playbooks/postgres.yml) after the descriptor is merged.
set -euo pipefail

app="${1:-}"
shift || true
extensions="$*"
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/tenants.sh
. "$root/scripts/lib/tenants.sh"
tenant_validate_name "$app"
[[ "$extensions" =~ ^[a-z0-9_\ ]*$ ]] || { echo 'invalid extension list' >&2; exit 1; }
conf="$root/postgres/tenants/$app.conf"
if [ -e "$conf" ]; then
  tenant_load "$conf"
  echo "$conf already exists; unchanged"
  exit 0
fi
cat > "$conf" <<EOF
# $app owns database ${app//-/_}; schema and migrations stay in its service repository.
EXTENSIONS="$extensions"
CONNECTION_LIMIT=$TENANT_DEFAULT_CONNECTION_LIMIT
EOF
tenant_load "$conf"
echo "Created $conf. Merge it after CI, then rerun the Ansible postgres playbook, which seeds the passwords. 'make seed-tenant APP=$app' is for local development only."
