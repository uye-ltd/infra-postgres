#!/usr/bin/env bash
# Print a PgBouncer userlist to a private destination or into a Compose file secret.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/tenants.sh
. "$root/scripts/lib/tenants.sh"
# shellcheck source=scripts/lib/secrets.sh
. "$root/scripts/lib/secrets.sh"
shopt -s nullglob
roles=() keys=()
for conf in "$root"/postgres/tenants/*.conf; do
  tenant_load "$conf"
  roles+=("${TENANT_DB}_app")
  keys+=("$(tenant_secret_key "$TENANT_APP" app)")
done
load_passwords "$root/docker/.env" "${keys[@]}"
for i in "${!roles[@]}"; do
  printf '"%s" "%s"\n' "${roles[i]}" "${PASSWORDS[${keys[i]}]}"
done
