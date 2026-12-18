#!/usr/bin/env bash
# Local development only: seed tenant passwords into the local docker/.env. Production passwords
# are seeded by Ansible (infra-ansible playbooks/postgres.yml) after the descriptor is merged.
set -euo pipefail

app="${1:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/tenants.sh
. "$root/scripts/lib/tenants.sh"
tenant_validate_name "$app"
env_file="${POSTGRES_ENV_FILE:-$root/docker/.env}"
[ -f "$env_file" ] || { echo "missing $env_file; run bootstrap.sh first" >&2; exit 1; }
# shellcheck source=scripts/lib/secrets.sh
. "$root/scripts/lib/secrets.sh"
mode="$(password_file_mode "$env_file")"

umask 077
tmp="$(mktemp "${env_file}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
cat "$env_file" > "$tmp"
for kind in owner app; do
  key="$(tenant_secret_key "$app" "$kind")"
  count="$(awk -v k="$key" 'index($0,k "=")==1 {n++} END {print n+0}' "$env_file")"
  [ "$count" -le 1 ] || { echo "duplicate $key in $env_file" >&2; exit 1; }
  if [ "$count" -eq 1 ]; then
    value="$(sed -n "s/^${key}=//p" "$env_file")"
    [[ "$value" =~ ^[0-9a-f]{64}$ ]] || { echo "invalid $key in $env_file" >&2; exit 1; }
    echo "$key already exists; keeping it"
  else
    printf '%s=%s\n' "$key" "$(openssl rand -hex 32)" >> "$tmp"
    echo "generated $key"
  fi
done
# Keep the server's group-readable mode (0640) across atomic replacement. Local .env files
# created by bootstrap keep their initial 0600 mode.
chmod "$mode" "$tmp"
mv "$tmp" "$env_file"
trap - EXIT
echo "Use the values in $env_file to configure the tenant service securely."
