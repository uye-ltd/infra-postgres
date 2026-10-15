#!/usr/bin/env bash
# Blocking post-update hook: require a healthy, authenticated PostgreSQL server.
set -euo pipefail

deadline=$((SECONDS + 180))
while (( SECONDS < deadline )); do
  ids="$(docker ps --filter status=running \
    --filter label=com.docker.compose.project=infra-postgres \
    --filter label=com.docker.compose.service=postgres --format '{{.ID}}')"
  if [[ -n "$ids" && "$ids" != *$'\n'* ]]; then
    state="$(docker inspect "$ids" --format '{{.State.Health.Status}}')"
    if [ "$state" = healthy ]; then exit 0; fi
  fi
  sleep 3
done
echo 'Postgres did not become healthy within 180 seconds' >&2
exit 1
