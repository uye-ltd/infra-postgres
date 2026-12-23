#!/usr/bin/env bash
# The optional offsite copy, end to end, with throwaway containers: backup, encryption, a real S3
# server with TLS and a write-only key, download, decryption and restore into an empty cluster.
# Every way to fail must leave the local backup intact and say so. Needs docker and openssl.
# docs/offsite-backup.md describes the same storage setup and the same restore; keep them equal.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
postgres_image="$(sed -n 's/^FROM //p' "$root/docker/postgres/Dockerfile")"
s3_image=docker.io/chrislusf/seaweedfs:4.59@sha256:99e4fa17c0e5e449e75faa67957a6216b4c342f9c5ab868474c25d5f028c3aef
aws_image=docker.io/amazon/aws-cli:2.44.6@sha256:e07188145126632ca45119edb68b75d58d1892d208eb5700b3ac669c1f0b5991
python_image=docker.io/library/python:3.14-alpine@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193
id="pg-offsite-test-$$"
image="$id"
bucket=ci-backups
tmp="$(mktemp -d)"

cleanup() {
  docker ps -aq --filter "label=$id" | xargs docker rm -fv > /dev/null 2>&1 || true
  docker volume rm -f "$id-backups" "$id-new-server" "$id-laptop" > /dev/null 2>&1 || true
  docker network rm "$id" > /dev/null 2>&1 || true
  docker image rm -f "$image" > /dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

step() { echo "--- $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
has() { grep -Fq -- "$2" <<< "$1" || fail "expected '$2' in: $1"; }
has_not() { if grep -Fq -- "$2" <<< "$1"; then fail "unexpected '$2'"; fi; }
run() { docker run --label "$id" --network "$id" "$@"; }

step 'building the image and starting two clusters and the storage'
docker build -q -t "$image" "$root/docker/pg-backup" > /dev/null
docker network create "$id" > /dev/null

# Certificates of a private CA, and keys with the characters real ones have.
mkdir "$tmp/s3" "$tmp/secrets" "$tmp/age"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj '/CN=ci-ca' \
  -keyout "$tmp/ca.key" -out "$tmp/secrets/ca.pem" 2> /dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj '/CN=storage' \
  -keyout "$tmp/s3/tls.key" -out "$tmp/tls.csr" 2> /dev/null
openssl x509 -req -in "$tmp/tls.csr" -CA "$tmp/secrets/ca.pem" -CAkey "$tmp/ca.key" -CAcreateserial -days 2 \
  -extfile <(echo 'subjectAltName=DNS:storage,DNS:tampered') -out "$tmp/s3/tls.pem" 2> /dev/null
admin_key="$(openssl rand -hex 16)"
reader_key="$(openssl rand -hex 16)"
access_key="$(openssl rand -hex 10)"
secret_key="$(openssl rand -hex 16)/+=$(openssl rand -hex 4)"
cat > "$tmp/s3/s3.json" <<JSON
{"identities": [
  {"name": "admin", "credentials": [{"accessKey": "admin", "secretKey": "$admin_key"}],
   "actions": ["Admin", "Read", "Write", "List"]},
  {"name": "reader", "credentials": [{"accessKey": "reader", "secretKey": "$reader_key"}],
   "actions": ["Read:$bucket", "List:$bucket"]},
  {"name": "backup", "credentials": [{"accessKey": "$access_key", "secretKey": "$secret_key"}], "actions": []}]}
JSON
printf '%s\n' "$access_key" > "$tmp/secrets/access_key_id"
printf '%s\n' "$secret_key" > "$tmp/secrets/secret_access_key"
chmod -R a+rX "$tmp/s3" "$tmp/secrets"

# age-keygen from the release the image uses; the image has only age.
docker build -q --target age -o "type=local,dest=$tmp/age" "$root/docker/pg-backup" > /dev/null
identity="$(docker run --rm --entrypoint sh -v "$tmp/age:/age:ro" "$image" -c \
  'tar -xzf /age/age.tar.gz -C /tmp && /tmp/age/age-keygen -pq 2>/dev/null')"
recipient="$(sed -n 's/^# public key: //p' <<< "$identity")"
[[ "$recipient" == age1pq1* ]] || fail 'age-keygen made no post-quantum key'

password="$(openssl rand -hex 32)"
printf '%s' "$password" > "$tmp/superuser_password"
for cluster in old new; do
  run -d --name "$id-$cluster" --network-alias "$cluster" -e POSTGRES_PASSWORD="$password" \
    -v "$root/postgres/tenant.sql:/tenant.sql:ro" "$postgres_image" > /dev/null
done
start_storage() {
  run -d --name "$id-storage" --network-alias storage -v "$tmp/s3:/s3:ro" "$s3_image" \
    mini -dir=/data -s3.config=/s3/s3.json -s3.port.https=8443 -s3.cert.file=/s3/tls.pem -s3.key.file=/s3/tls.key > /dev/null
}
start_storage

aws() { # <access key> <secret key> <arguments>
  local key="$1" secret="$2"
  shift 2
  run --rm -v "$tmp/secrets/ca.pem:/ca.pem:ro" -e AWS_ACCESS_KEY_ID="$key" -e AWS_SECRET_ACCESS_KEY="$secret" \
    -e AWS_CA_BUNDLE=/ca.pem -e AWS_REGION=us-east-1 -e AWS_ENDPOINT_URL=https://storage:8443 "$aws_image" "$@"
}
admin() { aws admin "$admin_key" "$@"; }
wait_for() { # <what> <command>
  local what="$1"
  shift
  for _ in $(seq 60); do if "$@" > /dev/null 2>&1; then return; fi; sleep 1; done
  fail "$what did not start"
}
wait_for storage admin s3api list-buckets
for cluster in old new; do
  wait_for "$cluster cluster" docker exec "$id-$cluster" psql -h 127.0.0.1 -U postgres -c 'SELECT 1'
done

step 'storage: versions, a lock, expiry and a key that can only write below one prefix'
admin s3api create-bucket --bucket "$bucket" --object-lock-enabled-for-bucket > /dev/null
admin s3api put-object-lock-configuration --bucket "$bucket" --object-lock-configuration \
  '{"ObjectLockEnabled": "Enabled", "Rule": {"DefaultRetention": {"Mode": "COMPLIANCE", "Days": 30}}}'
admin s3api put-bucket-lifecycle-configuration --bucket "$bucket" --lifecycle-configuration \
  '{"Rules": [{"ID": "expire", "Status": "Enabled", "Filter": {"Prefix": ""}, "Expiration": {"Days": 30},
    "NoncurrentVersionExpiration": {"NoncurrentDays": 30}, "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 1}}]}' > /dev/null
admin s3api put-bucket-policy --bucket "$bucket" --policy \
  '{"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Principal": {"AWS": "arn:aws:iam::000000000000:user/backup"},
    "Action": "s3:PutObject", "Resource": "arn:aws:s3:::'"$bucket"'/postgres/*"}]}'

sql() { docker exec "$id-$1" psql -X -q -At -v ON_ERROR_STOP=1 -U postgres -d "$2" -c "$3"; }
provision() { # <cluster> <password of the roles>
  local db
  for db in ci_alpha ci_beta; do
    docker exec -e OWNER_PASSWORD="$2" -e APP_PASSWORD="$2" "$id-$1" psql -X -q -U postgres -v db="$db" \
      -v extensions="$([ "$db" = ci_beta ] || echo vector)" -v connection_limit=20 -f /tenant.sql > /dev/null
  done
}
# backup <docker options> -- <command>: the image with the volume and password of the old server.
backup() {
  local options=()
  while [ "$1" != -- ]; do options+=("$1"); shift; done
  shift
  run -e PGHOST=old -v "$id-backups:/backups" -v "$tmp/superuser_password:/run/secrets/superuser_password:ro" \
    "${options[@]}" "$image" "$@"
}
offsite=(-e OFFSITE_ENDPOINT=https://storage:8443 -e OFFSITE_BUCKET="$bucket" -e OFFSITE_AGE_RECIPIENT="$recipient"
  -v "$tmp/secrets:/run/secrets/offsite:ro")
# What crond does: a job with an empty environment.
take_backup() { sleep 1; backup --rm "$@" -- env -i /bin/sh /backup.sh; }
send() { backup --rm "$@" -- env -i /bin/sh /offsite.sh; }
newest() { backup --rm -- sh -c 'ls -d /backups/2* | tail -n 1 | xargs basename'; }
metric() { docker exec "$1" wget -qO- http://127.0.0.1:9188/metrics | sed -n 's/^uye_[a-z_]* //p'; }
# Every version of every object, or None.
stored() {
  admin s3api list-object-versions --bucket "$bucket" --query 'Versions[].Key' --output text | tr '\t' '\n' | LC_ALL=C sort
}

step 'no settings: nothing changes'
take_backup > /dev/null # Before there is any tenant: a run without a dump.
empty="$(newest)"
provision old old-password
sql old ci_alpha "SET ROLE ci_alpha_owner;
  CREATE TABLE words (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, word text UNIQUE, meaning vector(3));
  INSERT INTO words (word, meaning) VALUES ('naïve', '[1,2,3]'), ('слово', '[4,5,6]');
  CREATE TABLE secrets (v text); REVOKE ALL ON secrets FROM ci_alpha_app;"
sql old ci_beta "SET ROLE ci_beta_owner; CREATE TABLE marker (v text);
  INSERT INTO marker SELECT gen_random_uuid() FROM generate_series(1, 100000);"
backup -d --name "$id-off" -- > /dev/null
docker exec "$id-off" env -i /bin/sh /backup.sh > /dev/null
[ "$(docker exec "$id-off" cat /etc/crontabs/root)" = '0 3 * * * /backup.sh >> /proc/1/fd/1 2>> /proc/1/fd/2' ] ||
  fail 'the crontab changed'
log="$(docker logs "$id-off" 2>&1 | grep -v '^crond: ')"
[ "$log" = $'[pg-backup] schedule: 0 3 * * *\n[pg-backup] retention: 14 days' ] || fail "the log changed: $log"
[ "$(docker exec "$id-off" sh -c "cd /backups/$(newest) && ls -A . .." | tr '\n' ' ')" = \
  ".: ci_alpha.dump ci_beta.dump complete globals.sql.gz  ..: .backup.lock $empty $(newest) " ] || fail 'the files changed'
[ "$(docker top "$id-off" -eo pid,args | sed '1d; s/^ *[0-9]* *//')" = 'crond -f -d 8' ] || fail 'another process runs'
if metric "$id-off" 2> /dev/null; then fail 'metrics are served without settings'; fi
has "$(send)" 'offsite copies are off'
first="$(newest)"

step 'partial or wrong settings: a clear error, and the local backup goes on'
backup -d --name "$id-partial" -e OFFSITE_BUCKET="$bucket" -e OFFSITE_REGION="$secret_key" -- > /dev/null
sleep 1
docker exec "$id-partial" env -i /bin/sh /backup.sh > /dev/null
docker exec "$id-partial" sh -c "test -s /backups/$(newest)/complete" || fail 'no local backup with partial settings'
log="$(docker logs "$id-partial" 2>&1)"
has "$log" 'ERROR: no offsite copies: OFFSITE_ENDPOINT must be https://host'
has "$log" 'ERROR: no offsite copies: OFFSITE_AGE_RECIPIENT must be'
has "$log" 'ERROR: no offsite copies: /run/secrets/offsite/secret_access_key must hold one value'
has_not "$log" "$secret_key"
has_not "$log" OFFSITE_BUCKET
if docker exec "$id-partial" /offsite.sh > /dev/null; then fail 'partial settings are not an error'; fi
[ "$(metric "$id-partial")" = 0 ] || fail 'partial settings are not visible in the metric'
[ "$(docker inspect -f '{{.State.Running}}' "$id-partial")" = true ] || fail 'partial settings stopped the container'
legacy="$(docker run --rm --entrypoint sh -v "$tmp/age:/age:ro" "$image" -c \
  'tar -xzf /age/age.tar.gz -C /tmp && /tmp/age/age-keygen -pq=false 2>/dev/null | sed -n "s/^# public key: //p"')"
for wrong in OFFSITE_ENDPOINT=http://storage:8333 OFFSITE_ENDPOINT=https://storage:8443/path OFFSITE_BUCKET=A_B \
             OFFSITE_PREFIX=../x "OFFSITE_AGE_RECIPIENT=${recipient%?}" "OFFSITE_AGE_RECIPIENT=${legacy:?}"; do
  if log="$(send "${offsite[@]}" -e "$wrong" 2>&1)"; then fail "accepted $wrong"; fi
  has "$log" "ERROR: no offsite copies: ${wrong%%=*} must"
done

step 'wrong key, storage down, damaged content: an error without secrets, then a complete copy'
mkdir "$tmp/wrong"
cp "$tmp/secrets/"* "$tmp/wrong/"
openssl rand -hex 20 > "$tmp/wrong/secret_access_key"
if log="$(send "${offsite[@]/#"$tmp/secrets:"/$tmp/wrong:}" 2>&1)"; then fail 'a wrong key was accepted'; fi
has "$log" "ERROR: offsite copy of $(newest)/globals.sql.gz failed, next try within an hour"
has_not "$log" "$(cat "$tmp/wrong/secret_access_key")"
# A storage that confirms another MD5 than the one of the file.
run -d --name "$id-tampered" --network-alias tampered -v "$tmp/s3:/s3:ro" "$python_image" python3 -c '
import http.server, ssl
class Handler(http.server.BaseHTTPRequestHandler):
    def do_PUT(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.send_header("ETag", "\"" + "0" * 32 + "\"")
        self.send_header("Content-Length", "0")
        self.end_headers()
server = http.server.HTTPServer(("", 8443), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/s3/tls.pem", "/s3/tls.key")
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()' > /dev/null
sleep 2
if log="$(send "${offsite[@]}" -e OFFSITE_ENDPOINT=https://tampered:8443 2>&1)"; then fail 'a damaged copy was accepted'; fi
has "$log" 'corrupted on transfer'
docker stop -t 2 "$id-storage" > /dev/null
if log="$(send "${offsite[@]}" 2>&1)"; then fail 'a dead storage is not an error'; fi
has "$log" 'ERROR: offsite copy of'
take_backup "${offsite[@]}" > /dev/null || fail 'a dead storage broke the local backup'
docker start "$id-storage" > /dev/null
wait_for storage admin s3api list-buckets
[ "$(stored)" = None ] || fail "a failed copy left objects: $(stored)"

step 'interrupted upload: nothing half-written, and no secret in the process list'
backup -d --name "$id-interrupted" "${offsite[@]}" -e RCLONE_BWLIMIT=200k -- sh /offsite.sh > /dev/null
args=''
for _ in $(seq 100); do
  args="$(docker top "$id-interrupted" -eo pid,args)"
  if grep -q 'ci_beta.dump.age' <<< "$args"; then break; fi
  sleep 0.2
done
has "$args" "ci_beta.dump.age"
has_not "$args" "$secret_key"
has_not "$args" "$access_key"
docker kill "$id-interrupted" > /dev/null
latest="$(newest)"
[ "$(stored | grep -c .)" = 2 ] || fail "expected globals and ci_alpha only: $(stored)"

step 'the hourly job sends the rest of the newest run, then the older ones, each file once'
# Both servers' real start: crond, metrics and one copy at once.
backup -d --name "$id-on" "${offsite[@]}" -- > /dev/null
wait_for 'the copy' docker exec "$id-on" grep -qx "$empty/complete" /backups/.offsite-sent
log="$(docker logs "$id-on" 2>&1)"
has "$log" "$latest: 2 files encrypted and stored"
has "$log" "$first: 4 files encrypted and stored"
has "$log" "$empty: 2 files encrypted and stored"
has "$(docker exec "$id-on" cat /etc/crontabs/root)" '30 * * * * /offsite.sh >> /proc/1/fd/1 2>> /proc/1/fd/2'
for name in on interrupted; do
  for secret in "$secret_key" "$access_key"; do
    has_not "$(docker inspect "$id-$name")" "$secret"
    has_not "$(docker logs "$id-$name" 2>&1)" "$secret"
  done
done
expected="$(docker exec "$id-on" sh -c 'cd /backups && ls -d 2*/*' | sed 's|.*|postgres/&.age|' | LC_ALL=C sort)"
[ "$(stored)" = "$expected" ] || fail "stored: $(stored)"
docker exec "$id-on" env -i /bin/sh /offsite.sh
[ "$(stored)" = "$expected" ] || fail 'a second run sent something again'
[ "$(metric "$id-on")" = "$(docker exec "$id-on" date -u -d "$(sed -E 's/(....)(..)(..)T(..)(..)(..)Z/\1-\2-\3 \4:\5:\6/' <<< "$latest")" +%s)" ] ||
  fail "metric $(metric "$id-on") is not the time of $latest"
# A copy must not make a local run look new, or it would outlive the local retention.
docker exec "$id-on" sh -ec 'cd /backups && mkdir 20000101T000000Z && cd 20000101T000000Z
  echo x | tee globals.sql.gz > complete && touch -d "2000-01-01 00:00:00" .'
has "$(docker exec "$id-on" env -i /bin/sh /offsite.sh)" '20000101T000000Z: 2 files encrypted and stored'
docker exec "$id-on" env -i /bin/sh /backup.sh > /dev/null
docker exec "$id-on" test ! -e /backups/20000101T000000Z || fail 'a copied run was not pruned'

step 'the key of the server reads, lists and deletes nothing; a lock keeps overwritten copies'
object="postgres/$latest/ci_alpha.dump.age"
version="$(admin s3api list-object-versions --bucket "$bucket" --prefix "$object" --query 'Versions[0].VersionId' --output text)"
server() { aws "$access_key" "$secret_key" s3api "$@" --bucket "$bucket" 2>&1; }
for attempt in "get-object --key $object /dev/null" "head-object --key $object" list-objects-v2 "delete-object --key $object" \
               "delete-object --key $object --version-id $version" "put-object --key elsewhere"; do
  # shellcheck disable=SC2086 # The attempts are argument lists.
  if log="$(server $attempt)"; then fail "the write-only key may $attempt"; fi
  grep -Eq 'AccessDenied|Forbidden' <<< "$log" || fail "$attempt: $log"
done
before="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
sleep 1
server put-object --key "$object" > /dev/null
if admin s3api delete-object --bucket "$bucket" --key "$object" --version-id "$version" > /dev/null 2>&1; then
  fail 'a locked copy was deleted'
fi
# Expire everything now. An unlocked bucket proves that the expiry ran.
admin s3api create-bucket --bucket ci-unlocked > /dev/null
aws admin "$admin_key" s3api put-object --bucket ci-unlocked --key x > /dev/null
for name in "$bucket" ci-unlocked; do
  admin s3api put-bucket-lifecycle-configuration --bucket "$name" --lifecycle-configuration \
    '{"Rules": [{"ID": "expire", "Status": "Enabled", "Filter": {"Prefix": ""}, "Expiration": {"Date": "2020-01-01T00:00:00Z"}}]}' > /dev/null
done
docker exec "$id-storage" sh -c \
  'echo "s3.lifecycle.run-shard -shards 0-15 -s3 localhost:18333 -runtime 5s" | weed shell -master 127.0.0.1:9333' > /dev/null 2>&1
if admin s3api head-object --bucket ci-unlocked --key x > /dev/null 2>&1; then fail 'the expiry did not run'; fi
has "$(admin s3api list-object-versions --bucket "$bucket" --prefix "$object" --query 'Versions[].VersionId')" "$version"

step 'restore on a new server: download, decrypt on another machine, one tenant, then everything'
laptop() {
  run --rm --entrypoint sh -v "$id-laptop:/laptop" -w /laptop -v "$tmp/secrets/ca.pem:/ca.pem:ro" -e IDENTITY="$identity" \
    -e RCLONE_CONFIG_OFFSITE_TYPE=s3 -e RCLONE_CONFIG_OFFSITE_PROVIDER=Other -e RCLONE_CONFIG_OFFSITE_REGION=us-east-1 \
    -e RCLONE_CONFIG_OFFSITE_ENDPOINT=https://storage:8443 -e RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID=reader \
    -e RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY="$reader_key" -e RCLONE_CA_CERT=/ca.pem "$image" -ec "$1"
}
# The newest copy of one file was overwritten above, so read the bucket as it was before.
has "$(laptop "rclone lsf --s3-version-at $before offsite:$bucket/postgres/" 2>&1)" "$latest/"
laptop "echo \"\$IDENTITY\" > /tmp/key
  rclone copy --s3-version-at $before offsite:$bucket/postgres/$latest $latest
  cd $latest
  test -e complete.age
  for f in *.age; do age -d -i /tmp/key -o \"\${f%.age}\" \"\$f\"; done
  rm -- *.age" 2>&1
provision new new-password
new_server() {
  run --rm -i -e PGHOST=new -v "$id-new-server:/backups" \
    -v "$tmp/superuser_password:/run/secrets/superuser_password:ro" "$image" "$@"
}
laptop "tar -cf - $latest" | new_server tar -xof - -C /backups
new_server /restore.sh ci_alpha "$latest" > /dev/null
[ "$(sql new ci_beta "SELECT to_regclass('marker') IS NULL")" = t ] || fail 'restoring one tenant touched another'
new_server sh -ec "for f in /backups/$latest/*.dump; do /restore.sh \"\$(basename \"\$f\" .dump)\" $latest; done" > /dev/null
# pg_dump writes a random token in \restrict lines; everything else must be equal: data, owners, grants.
contents() { docker exec "$id-$1" pg_dump -U postgres "$2" | grep -Ev '^\\(un)?restrict '; }
for db in ci_alpha ci_beta; do
  cmp <(contents old "$db") <(contents new "$db") || fail "$db differs after the restore"
done
[ "$(contents new ci_beta | wc -l)" -gt 100000 ] || fail 'the comparison compared nothing'
got="$(docker exec -e PGPASSWORD=new-password "$id-new" psql -X -At -h 127.0.0.1 -U ci_alpha_app -d ci_alpha \
  -c 'SELECT word FROM words ORDER BY id LIMIT 1')"
[ "$got" = 'naïve' ] || fail 'the runtime role cannot read with the password of the new server'
echo 'offsite copy and restore ok'
