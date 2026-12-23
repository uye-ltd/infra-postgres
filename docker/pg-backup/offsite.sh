#!/bin/sh
# Copy complete backup runs to an S3 storage, encrypted with age for a private key that this server
# never sees. Optional: without OFFSITE_* settings nothing here runs. The settings, the storage
# setup and the restore are in docs/offsite-backup.md.
#
#   /offsite.sh            send every complete run that was not sent yet, newest first (cron, hourly)
#   /offsite.sh configure  check the settings and keep them for cron (entrypoint.sh)
#   /offsite.sh metrics    one HTTP response for Prometheus (nc)
#
# backup.sh neither calls this script nor waits for it, so no failure here can cost a local backup.
set -eu
umask 077

CONFIG=/etc/offsite.env
SECRETS=/run/secrets/offsite

log() { echo "[pg-offsite] $(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

# valid <value> <extended regex>: one line that matches as a whole.
valid() { [ "$(printf '%s' "$1" | wc -l)" -eq 0 ] && printf '%s\n' "$1" | grep -Eqx "$2"; }

# One line per wrong setting. Never print a value: it may be a secret pasted into the wrong place.
problems() {
  valid "$OFFSITE_ENDPOINT" 'https://[A-Za-z0-9.-]+(:[0-9]+)?' ||
    echo 'OFFSITE_ENDPOINT must be https://host or https://host:port'
  valid "$OFFSITE_BUCKET" '[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]' || echo 'OFFSITE_BUCKET must be a bucket name'
  valid "$OFFSITE_REGION" '[A-Za-z0-9-]+' || echo 'OFFSITE_REGION must be a region name'
  valid "$OFFSITE_PREFIX" '[A-Za-z0-9_-]+' || echo 'OFFSITE_PREFIX must have only letters, digits, - and _'
  # age checks the checksum inside the key.
  if ! valid "$OFFSITE_AGE_RECIPIENT" 'age1pq1[a-z0-9]+' ||
     ! age -r "$OFFSITE_AGE_RECIPIENT" < /dev/null > /dev/null 2>&1; then
    echo 'OFFSITE_AGE_RECIPIENT must be a post-quantum age public key, age1pq1...'
  fi
  for name in access_key_id secret_access_key; do
    valid "$(cat "$SECRETS/$name" 2>/dev/null)" '[!-~]+' || echo "$SECRETS/$name must hold one value"
  done
}

configure() {
  rm -f "$CONFIG"
  if [ -z "${OFFSITE_ENDPOINT:-}${OFFSITE_BUCKET:-}${OFFSITE_REGION:-}${OFFSITE_PREFIX:-}${OFFSITE_AGE_RECIPIENT:-}" ] &&
     [ ! -e "$SECRETS/access_key_id" ] && [ ! -e "$SECRETS/secret_access_key" ]; then
    return
  fi
  OFFSITE_ENDPOINT="${OFFSITE_ENDPOINT:-}"
  OFFSITE_BUCKET="${OFFSITE_BUCKET:-}"
  OFFSITE_REGION="${OFFSITE_REGION:-us-east-1}"
  OFFSITE_PREFIX="${OFFSITE_PREFIX:-postgres}"
  OFFSITE_AGE_RECIPIENT="${OFFSITE_AGE_RECIPIENT:-}"
  found="$(problems)"
  if [ -n "$found" ]; then
    printf "OFFSITE_PROBLEMS='%s'\n" "$found" > "$CONFIG"
  else
    cat > "$CONFIG" <<EOF
OFFSITE_PROBLEMS=''
OFFSITE_ENDPOINT='$OFFSITE_ENDPOINT'
OFFSITE_BUCKET='$OFFSITE_BUCKET'
OFFSITE_REGION='$OFFSITE_REGION'
OFFSITE_PREFIX='$OFFSITE_PREFIX'
OFFSITE_AGE_RECIPIENT='$OFFSITE_AGE_RECIPIENT'
EOF
  fi
  chmod 0400 "$CONFIG"
}

if [ "${1:-}" = configure ]; then
  configure
  exit
fi

# Frozen by entrypoint.sh, because crond gives a job almost no environment.
# shellcheck disable=SC1091  # written by entrypoint.sh at container start
. /etc/backup.env
export PATH

# <run>/<file> for every file that is in the storage. It is outside the run directories, because a
# change inside one would renew its mtime and keep backup.sh from pruning it.
SENT="$BACKUP_DIR/.offsite-sent"

if [ "${1:-}" = metrics ]; then
  # Read the request first: closing a socket with unread data may discard the answer.
  # shellcheck disable=SC3045  # busybox ash has read -t
  while IFS= read -r -t 5 line && [ "${#line}" -gt 1 ]; do :; done
  newest="$(sed -n 's|^\(....\)\(..\)\(..\)T\(..\)\(..\)\(..\)Z/complete$|\1-\2-\3 \4:\5:\6|p' "$SENT" 2>/dev/null |
    sort | tail -n 1)"
  seconds=0
  [ -z "$newest" ] || seconds="$(date -u -d "$newest" +%s)"
  printf 'HTTP/1.0 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\n\r\n'
  cat <<EOF
# HELP uye_pg_backup_offsite_newest_timestamp_seconds Start time of the newest backup run that is completely in the offsite storage, 0 if none.
# TYPE uye_pg_backup_offsite_newest_timestamp_seconds gauge
uye_pg_backup_offsite_newest_timestamp_seconds $seconds
EOF
  exit
fi

[ -e "$CONFIG" ] || { log 'offsite copies are off'; exit 0; }
# shellcheck disable=SC1090  # written by configure
. "$CONFIG"
if [ -n "$OFFSITE_PROBLEMS" ]; then
  echo "$OFFSITE_PROBLEMS" | while IFS= read -r line; do log "ERROR: no offsite copies: $line"; done
  exit 1
fi

exec 9> "$BACKUP_DIR/.offsite.lock"
flock -n 9 || { log 'ERROR: the previous offsite copy is still running'; exit 1; }

secret_access_key="$(cat "$SECRETS/secret_access_key")"

# upload <file> <object>. The key may be allowed to do nothing but PutObject, so rclone neither looks
# at the bucket nor reads the object back. The check is in the request itself: rclone sends the MD5,
# the storage refuses other content, and rclone compares the MD5 in the answer with the file. That
# needs one PUT per file, hence the largest cutoff S3 allows. The credentials are only in the
# environment of the rclone process.
upload() {
  set -- copyto "$1" "offsite:$OFFSITE_BUCKET/$OFFSITE_PREFIX/$2" --config '' --no-check-dest \
    --contimeout 15s --timeout 2m --retries 1 --low-level-retries 3
  [ ! -s "$SECRETS/ca.pem" ] || set -- "$@" --ca-cert "$SECRETS/ca.pem"
  RCLONE_CONFIG_OFFSITE_TYPE=s3 RCLONE_CONFIG_OFFSITE_PROVIDER=Other \
    RCLONE_CONFIG_OFFSITE_ENDPOINT="$OFFSITE_ENDPOINT" RCLONE_CONFIG_OFFSITE_REGION="$OFFSITE_REGION" \
    RCLONE_CONFIG_OFFSITE_FORCE_PATH_STYLE=true RCLONE_CONFIG_OFFSITE_UPLOAD_CUTOFF=5G \
    RCLONE_CONFIG_OFFSITE_NO_CHECK_BUCKET=true RCLONE_CONFIG_OFFSITE_NO_HEAD=true \
    RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID="$(cat "$SECRETS/access_key_id")" \
    RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY="$secret_access_key" \
    rclone "$@"
}

staging=/var/tmp/offsite
rm -rf "$staging"
mkdir "$staging"
trap 'rm -rf "$staging"' EXIT
touch "$SENT"

# Newest first, and stop at the first failure: the next hour tries again.
for complete in $(find "$BACKUP_DIR" -mindepth 2 -maxdepth 2 -name complete | sort -r); do
  dir="${complete%/complete}"
  run="${dir##*/}"
  ! grep -Fqx "$run/complete" "$SENT" || continue
  count=0
  # `complete` goes last here too: a remote run without it is not whole.
  for file in "$dir/globals.sql.gz" "$dir"/*.dump "$complete"; do
    [ -e "$file" ] || continue # A cluster without tenants has no dump.
    object="$run/${file##*/}"
    ! grep -Fqx "$object" "$SENT" || continue
    if ! output="$(age -r "$OFFSITE_AGE_RECIPIENT" -o "$staging/file.age" "$file" 2>&1 &&
                   upload "$staging/file.age" "$object.age" 2>&1)"; then
      case "$output" in *"$secret_access_key"*) output='(output withheld, it repeats the secret key)';; esac
      log "ERROR: offsite copy of $object failed, next try within an hour:" \
        "$(echo "$output" | grep -v filippo.io/age/report | tail -n 1)"
      exit 1
    fi
    echo "$object" >> "$SENT"
    count=$((count + 1))
  done
  log "$run: $count files encrypted and stored"
done
