# Offsite copies

`postgres-backup` can copy every complete backup run to an S3 storage. It is off until its settings exist; without them the container behaves as if the feature were not there.

Every hour (at minute 30) `/offsite.sh` looks for complete runs that were not sent yet, newest first. It encrypts each file with `age` for a public key, uploads it with `rclone` as `<bucket>/<prefix>/<run>/<file>.age`, and records it in `/backups/.offsite-sent`. `complete.age` is sent last: a remote run without it is not whole. The local backup neither calls this job nor waits for it.

- **The server cannot read the copies.** It has only the public key.
- **The server cannot destroy the copies**, if the storage is set up as below. It never deletes anything there; the storage expires old copies itself.
- **Check of each upload:** rclone sends the MD5 of the encrypted file, the storage refuses other content, and rclone compares the MD5 in the answer. Reading the object back would need a key that can read. `age` finds any later damage when it decrypts.

## Settings

| Setting | Value |
|---|---|
| `OFFSITE_ENDPOINT` | `https://host` or `https://host:port`; plain HTTP is refused, addressing is path-style |
| `OFFSITE_BUCKET` | bucket name |
| `OFFSITE_REGION` | default `us-east-1` |
| `OFFSITE_PREFIX` | letters, digits, `-` and `_`; default `postgres` |
| `OFFSITE_AGE_RECIPIENT` | public key `age1pq1...`; older `age1...` keys are refused, because age calls them unsafe for files that are kept for years |
| `/run/secrets/offsite/access_key_id`, `/run/secrets/offsite/secret_access_key` | the write-only key, one value per file |
| `/run/secrets/offsite/ca.pem` | optional: certificate of a private CA, used instead of the public ones |

In production Ansible sets them; see "Offsite copies of the Postgres backups" in the infra-ansible README.

**Partial or wrong settings** stop only the offsite copies. The container keeps running, because stopping it would also stop the local backups, and it has no health check that could turn red. The log says `[pg-offsite] ... ERROR: no offsite copies: <setting> must ...` at the start and every hour.

**Monitoring.** With any setting present, port 9188 serves `uye_pg_backup_offsite_newest_timestamp_seconds`: the start time of the newest run that is completely in the storage, or 0. It grows old when an upload fails, when a setting is wrong and also when the local backup itself fails. A failed upload logs one `ERROR` line and is tried again in the next hour. Local pruning goes on after 14 days, so a storage that is down for longer loses the runs in between.

## Key pair

On your own machine, with age 1.3 or later (`brew install age rclone awscli`):

```bash
age-keygen -pq -o uye-backup.key
```

It prints the public key, `age1pq1...`, which goes into the settings. **Without the private key every copy is useless, and nobody can replace it.** Keep `uye-backup.key` offline in two places, for example on a USB stick at home and on paper somewhere else (it is one line), then delete it from the machine. It must never reach the server, a repository or CI.

For a new pair, change the public key in the settings. Keep the old private key until the last copy made for it has expired.

## Storage

It must run on another machine than this server, better in another place. It needs HTTPS, bucket versions, object lock and a policy per user. Tested with SeaweedFS 4.59. Garage has no versions, lock or policies, so there a stolen server could overwrite every copy. MinIO has them, but its public repository is archived and gets no fixes.

Create a user `backup` without any permission and an access key for it, then with the administrator's key:

```bash
export AWS_ENDPOINT_URL=https://s3.example.org AWS_REGION=us-east-1 AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
bucket=postgres-backups

aws s3api create-bucket --bucket $bucket --object-lock-enabled-for-bucket
aws s3api put-object-lock-configuration --bucket $bucket --object-lock-configuration \
  '{"ObjectLockEnabled": "Enabled", "Rule": {"DefaultRetention": {"Mode": "COMPLIANCE", "Days": 30}}}'
aws s3api put-bucket-lifecycle-configuration --bucket $bucket --lifecycle-configuration \
  '{"Rules": [{"ID": "expire", "Status": "Enabled", "Filter": {"Prefix": ""}, "Expiration": {"Days": 30},
    "NoncurrentVersionExpiration": {"NoncurrentDays": 30}, "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": 1}}]}'
aws s3api put-bucket-policy --bucket $bucket --policy \
  '{"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Principal": {"AWS": "arn:aws:iam::000000000000:user/backup"},
    "Action": "s3:PutObject", "Resource": "arn:aws:s3:::'$bucket'/postgres/*"}]}'
```

- **The key needs only `s3:PutObject` below the prefix.** Give it nothing else, above all no `s3:DeleteObject`. The form of `Principal` depends on the storage.
- **Object lock:** for 30 days nobody can delete a copy, not even the administrator. If the server overwrites one, the older version stays.
- **Lifecycle:** a copy expires after 30 days and its space is free after about 60. Change all four numbers of days together.
- No server-side encryption: the files are already encrypted, and it can change the MD5 that rclone compares.
- For the restore make a third key that can only read (`s3:GetObject`, `s3:GetObjectVersion`, `s3:ListBucket`, `s3:ListBucketVersions`) and keep it next to the private key.

## Restore

On your own machine, with the private key and the reading key:

```bash
export RCLONE_CONFIG_OFFSITE_TYPE=s3 RCLONE_CONFIG_OFFSITE_PROVIDER=Other RCLONE_CONFIG_OFFSITE_REGION=us-east-1 \
  RCLONE_CONFIG_OFFSITE_ENDPOINT=https://s3.example.org \
  RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID=... RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY=...
rclone lsf offsite:postgres-backups/postgres/
```

It lists one directory per run, named by its start in UTC. Take the newest one that has `complete.age`:

```bash
run=20260101T030000Z
rclone copy offsite:postgres-backups/postgres/$run $run
test -e $run/complete.age || echo 'NOT COMPLETE, take an older run'
for f in $run/*.age; do age -d -i uye-backup.key -o "${f%.age}" "$f"; done
rm $run/*.age
```

If somebody deleted or overwrote copies, add `--s3-version-at 2026-01-02` to `lsf` and `copy`: it shows the bucket as it was then. Do this once right after connecting the storage; only then you know that the stored private key fits.

Send the run to the server:

```bash
tar -cf - $run | ssh SERVER docker exec -i infra-postgres-postgres-backup-1 tar -xof - -C /backups
```

**One tenant.** Stop its service, then on the server:

```bash
docker exec infra-postgres-postgres-backup-1 /restore.sh lexikon 20260101T030000Z
```

**Everything, on a new server.**

1. Run `uye-deploy.yml` and `postgres.yml` of infra-ansible. They create the cluster, the databases and the roles, all with new passwords.
2. The executor may already have started applications. Stop it with `sudo systemctl stop uye-deploy.timer`, then `docker stop` everything except the three `infra-postgres` containers.
3. Put the secrets of the table below, as far as you have them, into their files in place of the new ones.
4. Send the run to the server as above and restore every database:

   ```bash
   docker exec infra-postgres-postgres-backup-1 sh -ec \
     'for f in /backups/20260101T030000Z/*.dump; do /restore.sh "$(basename "$f" .dump)" 20260101T030000Z; done'
   ```
5. Run the other playbooks in the install order of the infra-ansible README. They start the timer again.

Do not load `globals.sql.gz`: it would bring back the old passwords, also the one of `postgres`. It is there to look up a role that was created by hand. Delete the decrypted files at the end.

## What a copy does not contain

A run has every database of the cluster, with owners and grants, and the roles. The newest copy is up to a day old; there is no point-in-time recovery. Options set with `ALTER DATABASE ... SET` are in the dump, but `/restore.sh` does not apply them; `pg_restore --create -s -f - <db>.dump` shows them.

These secrets are only on the server, in `/etc/uye-deploy/secrets/`. Keep copies of the first two next to the private key:

| Secret | Without it |
|---|---|
| `proxy-service.env`: `APP_ENCRYPTION_KEY` | the proxy passwords in the database cannot be read |
| `lexikon.env`: `APP_TOKEN_SECRET` | every `lx_` API token stops working and has to be issued again |
| `keycloak-config.env`: `UYE_CONFIG_CLIENT_SECRET` | the configuration job cannot log in; follow "Recovery" in the infra-keycloak README. Users, passwords, passkeys and signing keys are in the database |
| `uye-gate.env`: `APP_ENCRYPTION_KEY` | everybody signs in again |
| `uyepress.env`: session secret, admin password hash, app tokens | the admin signs in again; hash and tokens have to be set again |

Everything else there is generated again by Ansible or comes from the Keychain and the `.env` file of the control machine (Turnstile, Google, Brevo, Cloudflare); the DeepL key of Lexikon has to be given again.

Data outside Postgres is not copied at all: the `uyepress_data` and `uyeradio_data` volumes, MongoDB, RabbitMQ, FileBrowser, Navidrome, Plex, SHM and `/data`.
