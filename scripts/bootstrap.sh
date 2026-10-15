#!/usr/bin/env bash
# First-time server setup. Run once on a fresh machine.
#
# Run this AS THE ghrunner USER, so INSTALL_DIR lands at /home/ghrunner/infra-postgres.
# That path is load-bearing: infra-runner's COMPOSE_FILE refers to ../infra-postgres/...,
# resolved relative to its own project dir /home/ghrunner/infra-runner.
#
# Prerequisites, in order:
#   1. infra-vault is deployed and unsealed on this server (it creates vault-net).
#   2. The superuser password exists in Vault:
#        vault kv put secret/postgres/superuser password="$(openssl rand -base64 32)"
#   3. An AppRole for this service exists (run inside the infra-vault checkout):
#        ./scripts/new-app-role.sh postgres
#      Put the printed role_id / secret_id into docker/.env below.
#   4. The three GHCR packages (postgres, postgres-init, pg-backup) are PUBLIC.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/uye-ltd/infra-postgres/main/scripts/bootstrap.sh | bash
#   or: bash scripts/bootstrap.sh
set -euo pipefail

REPO="https://github.com/uye-ltd/infra-postgres.git"
INSTALL_DIR="${INSTALL_DIR:-$HOME/infra-postgres}"

GREEN='\033[0;32m'; BOLD='\033[1m'; NC='\033[0m'
step() { echo -e "${GREEN}==>${NC} $*"; }
box()  { echo -e "${BOLD}$*${NC}"; }

for cmd in git make curl; do
  command -v "$cmd" &>/dev/null || { echo "Error: '$cmd' is required but not installed."; exit 1; }
done

# Docker socket check — common failure point on first run
if ! docker info >/dev/null 2>&1; then
  echo ""
  echo "Error: cannot connect to Docker."
  echo ""
  echo "  Fix:"
  echo "    sudo usermod -aG docker \$USER"
  echo "    exit   # disconnect SSH completely, then reconnect"
  echo ""
  echo "  A new SSH session is required — group changes don't apply to existing sessions."
  echo ""
  exit 1
fi

# Docker Compose v2 check (plugin, not standalone docker-compose)
if ! docker compose version >/dev/null 2>&1; then
  echo "Error: Docker Compose v2 plugin not found."
  echo "Install Docker Engine via: https://docs.docker.com/engine/install/ubuntu/"
  exit 1
fi

# postgres-init cannot reach Vault without this network, and compose declares it external.
if ! docker network inspect "${VAULT_NET:-vault-net}" >/dev/null 2>&1; then
  echo ""
  echo "Error: the '${VAULT_NET:-vault-net}' network does not exist."
  echo ""
  echo "  infra-vault must be deployed on this server first — it creates that network."
  echo "  See https://github.com/uye-ltd/infra-vault"
  echo ""
  exit 1
fi

# Clone or update the repository
if [ -d "$INSTALL_DIR/.git" ]; then
  step "Repository already exists — pulling latest..."
  git -C "$INSTALL_DIR" pull origin main
else
  step "Cloning repository to $INSTALL_DIR..."
  git clone "$REPO" "$INSTALL_DIR"
fi

cd "$INSTALL_DIR"

if [ ! -f docker/.env ]; then
  cp docker/.env.example docker/.env
  step "Created docker/.env from template"
  echo ""
  box "  Edit docker/.env now and set VAULT_ROLE_ID and VAULT_SECRET_ID,"
  box "  then re-run this script."
  echo ""
  exit 0
fi

if ! grep -qE '^VAULT_ROLE_ID=.+' docker/.env || ! grep -qE '^VAULT_SECRET_ID=.+' docker/.env; then
  echo ""
  echo "Error: VAULT_ROLE_ID and VAULT_SECRET_ID are empty in docker/.env."
  echo ""
  echo "  Generate them from the infra-vault checkout:"
  echo "    VAULT_TOKEN=<admin-token> ./scripts/new-app-role.sh postgres"
  echo ""
  exit 1
fi

# Pull the cosign-signed images rather than building from the `build:` keys — a local build would
# be unsigned yet carry the ghcr.io/uye-ltd/* tags, defeating the deployer's signature check.
step "Pulling the signed images..."
if ! docker compose -f docker/docker-compose.yml pull; then
  echo ""
  echo "Error: could not pull one or more images from ghcr.io/uye-ltd."
  echo ""
  echo "  Most likely the GHCR packages are still private. Make each of these public:"
  echo "    https://github.com/orgs/uye-ltd/packages/container/postgres/settings"
  echo "    https://github.com/orgs/uye-ltd/packages/container/postgres-init/settings"
  echo "    https://github.com/orgs/uye-ltd/packages/container/pg-backup/settings"
  echo ""
  echo "  The deployer authenticates as a GitHub App, and App installation tokens"
  echo "  cannot pull private GHCR packages — so this is required, not optional."
  echo ""
  echo "  (Also confirm CI has pushed the images at least once.)"
  echo ""
  exit 1
fi

step "Starting the stack (postgres-init → postgres → postgres-backup)..."
docker compose -f docker/docker-compose.yml up -d

echo ""
box "================================================================"
box "  Setup complete. Next steps:"
box "================================================================"
echo ""
echo "  1. Confirm the stack is healthy:"
echo "       make status        # postgres-init should show 'Exited (0)'"
echo "       make psql          # then: SELECT extversion FROM pg_extension WHERE extname='vector';"
echo ""
echo "  2. Register with the infra-runner deployer. In infra-runner's .env:"
echo ""
echo "     APPEND this to the EXISTING COMPOSE_FILE value — do not replace it. The line is"
echo "     shared with the vault and portainer overlays, and overwriting it silently"
echo "     unregisters those plugins:"
echo "       :../infra-postgres/deploy/docker-compose.infra-runner.yml"
echo ""
echo "     Then add these three new lines:"
echo "       POSTGRES_COMPOSE_DIR=$INSTALL_DIR"
echo "       POSTGRES_CERT_IDENTITY=https://github.com/uye-ltd/infra-postgres/.github/workflows/ci.yml@refs/heads/main"
echo "       POSTGRES_NET=postgres-net"
echo ""
echo "     (VAULT_TOKEN, VAULT_ADDR and VAULT_NET are already there from infra-vault —"
echo "      apply-tenants.sh reads them out of the deployer's environment.)"
echo ""
echo "     Check it, then recreate only the deployer:"
echo "       grep -E '^COMPOSE_FILE|^POSTGRES_|^VAULT_' .env"
echo "       docker compose up -d --no-deps deployer"
echo ""
echo "  3. Keep the on-server clone current (the deployer never git-pulls it):"
echo "       (crontab -l 2>/dev/null; echo '*/5 * * * * git -C $INSTALL_DIR pull --ff-only origin main') | crontab -"
echo ""
echo "  After that, every push to main rebuilds, signs, and auto-deploys — no SSH needed."
echo ""
