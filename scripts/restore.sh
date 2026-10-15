#!/usr/bin/env bash
# Restore ONE tenant database from a backup taken by the postgres-backup sidecar.
#
# Usage: ./scripts/restore.sh <db> [<timestamp>|latest]
#   <db>         the tenant's database name (snake_case), e.g. billing
#   <timestamp>  a run directory under /backups in the postgres-backup container; default latest.
#                List what is available with: make backups
#
# Only that database is touched: its contents are replaced inside a single transaction, so the
# restore either fully lands or fully rolls back. Other tenants, and all roles, are left alone.
# The heavy lifting is /restore.sh inside the pg-backup image; this wrapper only confirms.
set -euo pipefail

DB="${1:-}"
AT="${2:-latest}"
[ -n "$DB" ] || { echo "Usage: $0 <db> [<timestamp>|latest]   (see: make backups)"; exit 1; }

RED='\033[0;31m'; GREEN='\033[0;32m'; BOLD='\033[1m'; NC='\033[0m'
step() { echo -e "${GREEN}==>${NC} $*"; }

docker inspect postgres >/dev/null 2>&1 || { echo "Error: the 'postgres' container is not running."; exit 1; }
docker inspect postgres-backup >/dev/null 2>&1 || { echo "Error: the 'postgres-backup' container is not running."; exit 1; }

echo -e "${RED}${BOLD}"
echo "  This replaces EVERYTHING in database '${DB}' with the dump from run '${AT}'."
echo "  Open connections to '${DB}' are terminated. Stop the service that owns it first,"
echo "  or it will reconnect mid-restore and see a moving target."
echo -e "${NC}"
read -r -p "  Type the database name to continue: " confirm
[ "$confirm" = "$DB" ] || { echo "Aborted."; exit 1; }

step "Restoring ${DB} from ${AT}..."
docker exec postgres-backup /restore.sh "$DB" "$AT"

step "Restore complete."
echo ""
echo "  Restart the service that owns ${DB}. Its migrations will run against the restored schema."
