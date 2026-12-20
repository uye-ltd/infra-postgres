#!/bin/sh
set -eu

if [ "${1:-}" = --reload ]; then
  psql -XwqAt -h /tmp -p 6432 -U pgbouncer -d pgbouncer -c RELOAD >/dev/null
fi

export PGCONNECT_TIMEOUT=5
quote='"'
while read -r role password extra || [ -n "$role" ]; do
  [ -n "$role" ] || continue
  role=${role#"$quote"}
  role=${role%"$quote"}
  password=${password#"$quote"}
  password=${password%"$quote"}
  case "$role" in
    *_app) ;;
    *) echo 'invalid PgBouncer auth file role' >&2; exit 1 ;;
  esac
  [ -z "$extra" ] || exit 1
  if ! result=$(PGPASSWORD="$password" psql -XwqAt -h 127.0.0.1 -p 6432 \
    -U "$role" -d "${role%_app}" -c 'SELECT current_user' 2>/dev/null) || [ "$result" != "$role" ]; then
    echo "PgBouncer connection check failed for $role" >&2
    exit 1
  fi
done < /run/pgbouncer-auth/userlist.txt
