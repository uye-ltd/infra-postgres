# shellcheck shell=bash disable=SC2034  # the TENANT_* globals are this library's output
# Shared tenant helpers, sourced by scripts/apply-tenants.sh, scripts/new-tenant.sh and CI.
#
# A tenant is declared by postgres/tenants/<app>.conf. The file name is the tenant's name
# (kebab-case, matching the service repo); the body holds a few KEY=value settings:
#
#   EXTENSIONS="vector pg_trgm"   # space-separated, created in the tenant's database
#   CONNECTION_LIMIT=20           # per-database connection cap, -1 for unlimited
#
# The file is parsed, never sourced: it is data, and a whitelist keeps it that way.

TENANT_DEFAULT_CONNECTION_LIMIT=20

# tenant_vault_path <app> <owner|app> — where a tenant role's password lives (KV v2, field
# `password`). Two paths rather than two fields so a service's runtime policy can be granted the
# app password without the owner one.
tenant_vault_path() {
  echo "secret/postgres/tenants/$1/$2"
}

# tenant_validate_name <app> — kebab-case, starting with a letter, short enough that
# "<db>_owner" fits in Postgres' 63-byte identifier limit, and not a built-in database.
tenant_validate_name() {
  local app="$1"
  if [[ ! "$app" =~ ^[a-z][a-z0-9-]{0,47}$ ]] || [[ "$app" == *- ]]; then
    echo "invalid tenant name '$app': lowercase letters, digits and hyphens, starting with a letter, at most 48 chars" >&2
    return 1
  fi
  case "${app//-/_}" in
    postgres|template0|template1)
      echo "invalid tenant name '$app': reserved database name" >&2
      return 1 ;;
  esac
}

# tenant_load <path/to/app.conf> — parse and validate one descriptor. On success sets
#   TENANT_APP, TENANT_DB, TENANT_EXTENSIONS, TENANT_CONNECTION_LIMIT
#   TENANT_PSQL_VARS  array of `-v name=value` arguments for postgres/tenant.sql
tenant_load() {
  local conf="$1" line key value lineno=0

  TENANT_APP="$(basename "$conf" .conf)"
  tenant_validate_name "$TENANT_APP" || return 1
  # Postgres identifiers cannot contain hyphens without quoting, so SQL objects use snake_case
  # while the file name and the Vault path keep the service's kebab-case name.
  TENANT_DB="${TENANT_APP//-/_}"
  TENANT_EXTENSIONS=""
  TENANT_CONNECTION_LIMIT="$TENANT_DEFAULT_CONNECTION_LIMIT"

  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    # Strip comments and surrounding whitespace.
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || continue

    if [[ ! "$line" =~ ^([A-Z_]+)=(.*)$ ]]; then
      echo "$conf:$lineno: expected KEY=value" >&2
      return 1
    fi
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    # Allow the value to be wrapped in one pair of double quotes.
    if [[ "$value" =~ ^\"(.*)\"$ ]]; then value="${BASH_REMATCH[1]}"; fi

    case "$key" in
      EXTENSIONS)
        [[ "$value" =~ ^[a-z0-9_\ ]*$ ]] || {
          echo "$conf:$lineno: EXTENSIONS must be space-separated lowercase extension names" >&2
          return 1
        }
        TENANT_EXTENSIONS="$value" ;;
      CONNECTION_LIMIT)
        [[ "$value" =~ ^(-1|[0-9]+)$ ]] || {
          echo "$conf:$lineno: CONNECTION_LIMIT must be a non-negative integer or -1" >&2
          return 1
        }
        TENANT_CONNECTION_LIMIT="$value" ;;
      *)
        echo "$conf:$lineno: unknown key '$key' (allowed: EXTENSIONS, CONNECTION_LIMIT)" >&2
        return 1 ;;
    esac
  done < "$conf"

  TENANT_PSQL_VARS=(
    -v "db=${TENANT_DB}"
    -v "extensions=${TENANT_EXTENSIONS}"
    -v "connection_limit=${TENANT_CONNECTION_LIMIT}"
  )
}
