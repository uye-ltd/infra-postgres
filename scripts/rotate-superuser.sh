#!/usr/bin/env bash
# Rotate the live cluster password and the server-side Compose secret source together.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
env_file=docker/.env
# shellcheck source=scripts/lib/secrets.sh
. scripts/lib/secrets.sh
load_passwords "$env_file" POSTGRES_PASSWORD
mode="$(password_file_mode "$env_file")"
old_password="${PASSWORDS[POSTGRES_PASSWORD]}"
superuser="$(sed -n 's/^POSTGRES_USER=//p' "$env_file")"
superuser="${superuser:-postgres}"
[[ "$superuser" =~ ^[a-z_][a-z0-9_]*$ ]] || { echo 'invalid POSTGRES_USER' >&2; exit 1; }

# A manual recreate must use the images already verified by infra-runner.
for image in postgres pg-backup; do
  ref="ghcr.io/uye-ltd/$image"
  latest="$(docker image inspect "$ref:latest" --format '{{.Id}}')"
  verified="$(docker image inspect "$ref:verified" --format '{{.Id}}')"
  [ "$latest" = "$verified" ] || { echo "$ref:latest is not the verified image" >&2; exit 1; }
done

new_password="$(openssl rand -hex 32)"
umask 077
tmp="$(mktemp "${env_file}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
while IFS= read -r line || [ -n "$line" ]; do
  if [[ "$line" == POSTGRES_PASSWORD=* ]]; then
    printf 'POSTGRES_PASSWORD=%s\n' "$new_password"
  else
    printf '%s\n' "$line"
  fi
done < "$env_file" > "$tmp"
chmod "$mode" "$tmp"

change_role() {
  local password="$1"
  NEW_PASSWORD="$password" env -u POSTGRES_PASSWORD docker compose -f docker/docker-compose.yml exec -T \
    -e NEW_PASSWORD postgres psql -X -v ON_ERROR_STOP=1 -v "role=$superuser" \
    -U "$superuser" -d postgres <<'SQL'
\getenv new_password NEW_PASSWORD
ALTER ROLE :"role" PASSWORD :'new_password';
SQL
}

change_role "$new_password"
if ! mv "$tmp" "$env_file"; then
  echo 'Cannot update docker/.env; attempting to restore the old database password' >&2
  change_role "$old_password" || echo 'Recovery required: set database password to the value in docker/.env' >&2
  exit 1
fi
trap - EXIT
unset old_password new_password

env -u POSTGRES_PASSWORD POSTGRES_TAG=latest PG_BACKUP_TAG=latest \
  docker compose -f docker/docker-compose.yml up -d --wait --no-deps --no-build --pull never --force-recreate postgres
env -u POSTGRES_PASSWORD POSTGRES_TAG=latest PG_BACKUP_TAG=latest \
  docker compose -f docker/docker-compose.yml up -d --wait --no-deps --no-build --pull never --force-recreate postgres-backup
env -u POSTGRES_PASSWORD docker compose -f docker/docker-compose.yml exec -T postgres-backup /backup.sh
echo 'Superuser password rotated; Postgres and backup containers now use the new secret.'
