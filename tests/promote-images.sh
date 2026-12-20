#!/usr/bin/env bash
# The watched tags must not move until all candidates have valid signatures.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/state"
export CALLS="$tmp/calls" STATE="$tmp/state"
export GITHUB_REPOSITORY=uye-ltd/infra-postgres GITHUB_REPOSITORY_OWNER=uye-ltd
export GITHUB_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export PATH="$tmp/bin:$PATH"

cat > "$tmp/bin/cosign" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'cosign %s\n' "$*" >> "$CALLS"
ref="${*: -1}"
name="${ref##*/}"
name="${name%%[:@]*}"
[ ! -e "$STATE/fail_$name" ] || exit 1
case "$name" in
  postgres) char=a ;;
  pg-backup) char=b ;;
  pgbouncer) char=c ;;
  *) exit 1 ;;
esac
if [[ "$ref" == *@* && -e "$STATE/fail_digest_$name" ]]; then exit 1; fi
digest="sha256:$(printf '%064d' 0 | tr 0 "$char")"
[ ! -e "$STATE/invalid_$name" ] || digest=invalid
jq -nc --arg digest "$digest" '[{critical:{image:{"docker-manifest-digest":$digest}}}]'
STUB

cat > "$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'docker %s\n' "$*" >> "$CALLS"
metadata=''
previous=''
for arg in "$@"; do
  if [ "$previous" = --metadata-file ]; then metadata="$arg"; break; fi
  previous="$arg"
done
[ -n "$metadata" ] || exit 1
ref="${*: -1}"
digest="${ref##*@}"
[ ! -e "$STATE/mismatch" ] || digest="sha256:$(printf '%064d' 0)"
jq -nc --arg digest "$digest" '{"containerimage.descriptor":{digest:$digest}}' > "$metadata"
STUB
chmod +x "$tmp/bin/cosign" "$tmp/bin/docker"

run() { bash "$root/scripts/promote-images.sh" > "$tmp/output" 2>&1; }
reset() { : > "$CALLS"; rm -f "${STATE:?}"/*; }
count() { grep -c "^$1 " "$CALLS" || true; }

reset
run
[ "$(count cosign)" -eq 6 ] && [ "$(count docker)" -eq 3 ]
[ "$(head -n 6 "$CALLS" | grep -c '^cosign ')" -eq 6 ]
grep -q -- '--certificate-identity https://github.com/uye-ltd/infra-postgres/.github/workflows/ci.yml@refs/heads/main' "$CALLS"
grep -q -- '--prefer-index=false' "$CALLS"

reset
touch "$STATE/fail_pgbouncer"
if run; then echo 'signature failure did not stop promotion' >&2; exit 1; fi
[ "$(count docker)" -eq 0 ]

reset
touch "$STATE/invalid_postgres"
if run; then echo 'malformed digest did not stop promotion' >&2; exit 1; fi
[ "$(count docker)" -eq 0 ]

reset
touch "$STATE/fail_digest_pgbouncer"
if run; then echo 'digest signature failure did not stop promotion' >&2; exit 1; fi
[ "$(count docker)" -eq 0 ]

reset
touch "$STATE/mismatch"
if run; then echo 'digest mismatch did not stop promotion' >&2; exit 1; fi
[ "$(count docker)" -eq 1 ]

echo 'image promotion checks passed'
