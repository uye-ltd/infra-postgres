#!/usr/bin/env bash
# Restore a pg_dumpall archive produced by the postgres-backup sidecar.
#
# Usage: ./scripts/restore.sh <file.sql.gz>
#   <file.sql.gz> is a path INSIDE the postgres-backup container, i.e. under /backups.
#   List what is available with: make backups
#
# The dumps are cluster-wide and taken with --clean --if-exists, so replaying one DROPs and
# recreates every database and role it contains. This is destructive. It prompts first.
set -euo pipefail

FILE="${1:-}"
[ -n "$FILE" ] || { echo "Usage: $0 <file.sql.gz>   (path inside the container, e.g. /backups/uye-20260709T030000Z.sql.gz)"; exit 1; }

RED='\033[0;31m'; GREEN='\033[0;32m'; BOLD='\033[1m'; NC='\033[0m'
step() { echo -e "${GREEN}==>${NC} $*"; }

docker inspect postgres >/dev/null 2>&1 || { echo "Error: the 'postgres' container is not running."; exit 1; }

docker exec postgres-backup test -f "$FILE" || {
  echo "Error: $FILE not found in the postgres-backup container."
  echo "Available:"
  docker exec postgres-backup ls -1 /backups
  exit 1
}

echo -e "${RED}${BOLD}"
echo "  This replays a cluster-wide dump taken with --clean --if-exists."
echo "  Every database and role in ${FILE} will be DROPPED and recreated."
echo -e "${NC}"
read -r -p "  Type the word 'restore' to continue: " confirm
[ "$confirm" = "restore" ] || { echo "Aborted."; exit 1; }

step "Streaming ${FILE} into the server..."
# gunzip in the backup container (which owns the file), pipe through the host, psql in the
# postgres container. ON_ERROR_STOP is deliberately off: --clean emits DROPs for objects that may
# not exist on a fresh cluster, and those errors are expected and harmless.
docker exec postgres-backup gunzip -c "$FILE" \
  | docker exec -i postgres psql -U "${POSTGRES_USER:-postgres}" -d postgres -f -

step "Restore complete."
echo ""
echo "  Verify with:  make psql   then   \\l   and   \\du"
