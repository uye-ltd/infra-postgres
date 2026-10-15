#!/usr/bin/env bash
# Prove the tenant privilege model that postgres/tenant.sql promises, against a real cluster on
# which tests/apply-tenants.sh has already run:
#   - <db>_owner can run migrations and set per-database options
#   - <db>_app can read and write rows, but cannot change the schema
#   - neither can reach another tenant's database
#
# Env: PGHOST / PGPORT for the cluster, OWNER_PASSWORD and APP_PASSWORD as used by apply-tenants.sh.
set -euo pipefail

: "${OWNER_PASSWORD:?OWNER_PASSWORD is required}"
: "${APP_PASSWORD:?APP_PASSWORD is required}"

failures=0

# as <role> <db> <sql> — run one statement as a tenant role.
as() {
  local role="$1" db="$2" sql="$3" pw
  case "$role" in
    *_owner) pw="$OWNER_PASSWORD" ;;
    *)       pw="$APP_PASSWORD" ;;
  esac
  PGUSER="$role" PGPASSWORD="$pw" psql -X -At -v ON_ERROR_STOP=1 -d "$db" -c "$sql"
}

allowed() {
  local desc="$1"; shift
  if out="$(as "$@" 2>&1)"; then
    echo "ok    $desc"
  else
    echo "FAIL  $desc — expected success, got: $out"
    failures=$((failures + 1))
  fi
}

# Must fail, and for the right reason: a typo'd statement also "fails".
denied() {
  local desc="$1"; shift
  if out="$(as "$@" 2>&1)"; then
    echo "FAIL  $desc — expected permission denied, but it succeeded"
    failures=$((failures + 1))
  elif [[ "$out" == *"permission denied"* || "$out" == *"must be owner"* ]]; then
    echo "ok    $desc"
  else
    echo "FAIL  $desc — failed for the wrong reason: $out"
    failures=$((failures + 1))
  fi
}

allowed "owner creates a table (with a vector column and a sequence)" \
  ci_alpha_owner ci_alpha \
  "CREATE TABLE IF NOT EXISTS items (id bigserial PRIMARY KEY, name text NOT NULL, embedding vector(3))"
allowed "owner sets a per-database option" \
  ci_alpha_owner ci_alpha "ALTER DATABASE ci_alpha SET statement_timeout = '30s'"

allowed "app inserts (needs the sequence grant too)" \
  ci_alpha_app ci_alpha "INSERT INTO items (name, embedding) VALUES ('isolation', '[1,2,3]')"
allowed "app selects" \
  ci_alpha_app ci_alpha "SELECT count(*) FROM items"
allowed "owner revokes one table grant" \
  ci_alpha_owner ci_alpha "REVOKE SELECT ON items FROM ci_alpha_app"
PGUSER=postgres PGPASSWORD="${PGPASSWORD:-}" psql -X -q -v ON_ERROR_STOP=1 -d postgres \
  -v db=ci_alpha -v extensions=vector -v connection_limit=20 \
  -f "$(cd "$(dirname "$0")/.." && pwd)/postgres/tenant.sql"
denied "reapplying template preserves per-table revoke" \
  ci_alpha_app ci_alpha "SELECT count(*) FROM items"
allowed "owner restores table grant for later checks" \
  ci_alpha_owner ci_alpha "GRANT SELECT ON items TO ci_alpha_app"
allowed "app updates and deletes" \
  ci_alpha_app ci_alpha "UPDATE items SET name = name WHERE false; DELETE FROM items WHERE false"

denied "app cannot create a table"    ci_alpha_app ci_alpha "CREATE TABLE sneaky (id int)"
denied "app cannot drop a table"      ci_alpha_app ci_alpha "DROP TABLE items"
denied "app cannot alter a table"     ci_alpha_app ci_alpha "ALTER TABLE items ADD COLUMN x int"
denied "app cannot set db options"    ci_alpha_app ci_alpha "ALTER DATABASE ci_alpha SET work_mem = '1GB'"

denied "app cannot connect to another tenant"   ci_alpha_app   ci_beta "SELECT 1"
denied "owner cannot connect to another tenant" ci_alpha_owner ci_beta "SELECT 1"

if [ "$failures" -ne 0 ]; then
  echo "${failures} isolation check(s) failed"
  exit 1
fi
echo "tenant isolation holds"
