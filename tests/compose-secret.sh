#!/usr/bin/env bash
# Exercise Compose's environment-sourced secret through infra-runner's socket proxy.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
project="infra-postgres-ci-${GITHUB_RUN_ID:-$$}"
proxy="${project}-proxy"
POSTGRES_PASSWORD="$(printf '%064d' 1)"
export POSTGRES_PORT=55433 POSTGRES_TAG=ci PG_BACKUP_TAG=ci
export POSTGRES_NET="${project}-net"
compose=(docker compose -p "$project" -f "$root/docker/docker-compose.yml")

cleanup() {
  rm -f "$root/docker/.env" "$root/postgres/tenants/ci-alpha.conf"
  DOCKER_HOST='' "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  DOCKER_HOST='' docker rm -f "$proxy" >/dev/null 2>&1 || true
}
[ ! -e "$root/docker/.env" ] && [ ! -e "$root/postgres/tenants/ci-alpha.conf" ] || {
  echo 'integration test refuses to overwrite local secrets or tenants' >&2; exit 1;
}
trap cleanup EXIT
printf 'POSTGRES_PASSWORD=%s\nTENANT_CI_ALPHA_OWNER_PASSWORD=%064d\nTENANT_CI_ALPHA_APP_PASSWORD=%064d\n' \
  "$POSTGRES_PASSWORD" 2 3 > "$root/docker/.env"
chmod 0600 "$root/docker/.env"
printf 'EXTENSIONS="vector"\nCONNECTION_LIMIT=5\n' > "$root/postgres/tenants/ci-alpha.conf"

"${compose[@]}" build postgres postgres-backup
docker run -d --name "$proxy" -p 127.0.0.1:52375:2375 \
  -v /var/run/docker.sock:/var/run/docker.sock:ro \
  -e CONTAINERS=1 -e NETWORKS=1 -e IMAGES=1 -e VOLUMES=1 \
  -e POST=1 -e DELETE=1 -e INFO=1 \
  tecnativa/docker-socket-proxy@sha256:1f3a6f303320723d199d2316a3e82b2e2685d86c275d5e3deeaf182573b47476 >/dev/null
export DOCKER_HOST=tcp://127.0.0.1:52375
for _ in {1..30}; do
  if docker info --format '{{.ServerVersion}}' >/dev/null 2>&1; then break; fi
  sleep 1
done
docker info --format '{{.ServerVersion}}' >/dev/null
"${compose[@]}" up -d --wait --no-build

id="$("${compose[@]}" ps -q postgres)"
if docker inspect "$id" --format '{{json .Config.Env}}' | grep -q "$POSTGRES_PASSWORD"; then
  echo 'superuser password leaked into container environment' >&2; exit 1
fi
if docker inspect "$id" --format '{{json .Mounts}}' | grep -q '"Type":"bind"'; then
  echo 'postgres has a host bind mount' >&2; exit 1
fi
# shellcheck disable=SC2016 # Expanded inside the container.
DOCKER_HOST='' "${compose[@]}" exec -T postgres sh -ec \
  'PGPASSWORD=$(cat /run/secrets/superuser_password) psql -X -At -h 127.0.0.1 -U postgres -d postgres -c "SELECT 1"' \
  | grep -qx 1
export PSQL_IMAGE=ghcr.io/uye-ltd/postgres:ci POSTGRES_COMPOSE_DIR="$root"
"$root/scripts/apply-tenants.sh"
"$root/scripts/apply-tenants.sh"
DOCKER_HOST='' "${compose[@]}" exec -T postgres psql -X -At -U postgres -d postgres \
  -c "SELECT 1 FROM pg_database WHERE datname='ci_alpha'" | grep -qx 1
DOCKER_HOST='' "${compose[@]}" exec -T postgres psql -X -U postgres -d ci_alpha \
  -c "SET ROLE ci_alpha_owner; CREATE TABLE secret_check (value text); INSERT INTO secret_check VALUES ('before');" >/dev/null
DOCKER_HOST='' "${compose[@]}" exec -T postgres-backup env -i /bin/sh /backup.sh
DOCKER_HOST='' "${compose[@]}" exec -T postgres-backup sh -ec \
  'test -s /backups/*/ci_alpha.dump && test -s /backups/*/complete'
DOCKER_HOST='' "${compose[@]}" exec -T postgres psql -X -U postgres -d ci_alpha \
  -c "UPDATE secret_check SET value='after'" >/dev/null
DOCKER_HOST='' "${compose[@]}" exec -T postgres-backup /restore.sh ci_alpha latest
DOCKER_HOST='' "${compose[@]}" exec -T postgres psql -X -At -U postgres -d ci_alpha \
  -c 'SELECT value FROM secret_check' | grep -qx before
echo 'Compose secrets, tenant hook, and backup/restore work through the deployer socket proxy'
