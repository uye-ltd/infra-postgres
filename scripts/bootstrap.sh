#!/usr/bin/env bash
# Prepare a fresh server checkout. infra-runner performs the verified initial deploy.
set -euo pipefail

repo=https://github.com/uye-ltd/infra-postgres.git
install_dir="${INSTALL_DIR:-$HOME/infra-postgres}"
if ! command -v git >/dev/null || ! command -v openssl >/dev/null || ! command -v docker >/dev/null; then
  echo 'git, openssl and docker are required' >&2; exit 1;
fi
docker info >/dev/null 2>&1 || { echo 'Docker API is unavailable' >&2; exit 1; }
docker compose version >/dev/null || exit 1

if [ -d "$install_dir/.git" ]; then
  git -C "$install_dir" pull --ff-only origin main
else
  git clone "$repo" "$install_dir"
fi
cd "$install_dir"

umask 077
if [ ! -f docker/.env ]; then
  password="$(openssl rand -hex 32)"
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == POSTGRES_PASSWORD= ]]; then
      printf 'POSTGRES_PASSWORD=%s\n' "$password"
    else
      printf '%s\n' "$line"
    fi
  done < docker/.env.example > docker/.env
fi
chmod 0600 docker/.env
# shellcheck source=scripts/lib/secrets.sh
. scripts/lib/secrets.sh
load_passwords docker/.env POSTGRES_PASSWORD
docker compose -f docker/docker-compose.yml config --quiet

cat <<EOF
Checkout and server-only docker/.env are ready at $install_dir.
In infra-runner/.env, append ../infra-postgres/deploy/docker-compose.infra-runner.yml
to COMPOSE_FILE and set POSTGRES_COMPOSE_DIR=$install_dir and POSTGRES_NET=postgres-net.
Then run 'docker compose up -d --no-deps deployer' in infra-runner.
The deployer verifies both signed images before starting Postgres and backup.
After startup, run 'make backup' once and check the deployer's /health endpoint.
EOF
