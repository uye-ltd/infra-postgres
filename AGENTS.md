# AGENTS.md

## Commits

After each sufficiently large, meaningful change, stop and give the user a ready-to-use commit
message. Never run `git commit`; the user commits manually.

## Ownership

Postgres 18 + pgvector, one cluster with one database per tenant. This repo owns the cluster and
tenant boundary: databases, owner/app roles, passwords, isolation, extensions, and backups.
Service schemas, migrations and deploys belong to the service repos. Keep `postgres/tenant.sql`
and `docs/tenant-contract.md` aligned.

## Delivery

CI never deploys. On `main`, self-hosted infra-runner jobs build the `postgres` and `pg-backup`
images with Buildah, push SHA tags and cosign-sign their digests. A promotion job verifies both
signatures before moving `latest`. infra-runner's pull-based deployer verifies the exact signing
identity (`infra-postgres/.github/workflows/ci.yml@refs/heads/main`) and deploys one service per
plugin. There is no SSH step or server deploy credential in GitHub.

`deploy/postgres.plugin` and `deploy/pg-backup.plugin` are mounted as
`/plugins/00-postgres.plugin` and `/plugins/10-pg-backup.plugin`, respectively. That order starts
Postgres first. Each descriptor controls exactly one image and service. The Postgres descriptor
has a blocking health wait after image updates and a blocking tenant hook on every poll. Failed
signature verification or a blocking hook makes the deployer `/health` return 503.

The deployer updates images, not the server checkout. A fast-forward-only cron updates the clone
at `/home/ghrunner/infra-postgres` every five minutes. Protect `main` with required CI checks:
SQL, descriptors and hook scripts are read from that checkout, not from a signed image.

## Server secrets

The ignored `docker/.env` starts at mode `0600` locally. On the server, Ansible sets mode `0640`
with the dedicated `infra-postgres-secrets` group and adds that numeric GID to the
capability-limited deployer. The `docker/` directory is setgid so atomic secret updates keep
that group. It
contains `POSTGRES_PASSWORD` and per-tenant keys
`TENANT_<APP>_OWNER_PASSWORD` / `TENANT_<APP>_APP_PASSWORD`, with `<APP>` uppercase and hyphens
replaced by underscores. Every password is 64 lowercase hex characters. Use `scripts/bootstrap.sh`
for the first superuser password and `make seed-tenant APP=<name>` before merging a new tenant.

Compose's environment-sourced secret supplies `/run/secrets/superuser_password` to Postgres and
backup. It is a file in the container, sourced from server `.env`, not a Swarm encrypted secret.
The tenant hook parses only required keys; it does not source `.env`. It sends role passwords to a
temporary psql container on stdin, uses `postgres:verified` with `--pull=never`, and never puts
password values in Docker argv or container configuration. The deployer sees the server checkout
read-only, including `.env`; treat the deployer as host-root-equivalent.

`POSTGRES_PASSWORD_FILE` seeds an empty cluster only. Changing `.env` alone does not rotate the
live database password. Use `make rotate-superuser`, which updates the role, rewrites `.env`,
recreates the two services from locally verified images, and takes a backup. Tenant password
changes are applied by the next tenant hook cycle and require updating the service secret.

## Compose constraints

- No service in `docker/docker-compose.yml` may declare a host bind mount. The deployer runs
  Compose inside its own container, so bind source paths would resolve incorrectly on the Docker
  host. Configuration is baked into images; persistent state uses named volumes.
- `PLUGIN_COMPOSE_DIR=/workspace-postgres/docker` holds both the Compose file and server `.env`.
  Compose runs with no `-f` or `--env-file`. Optional variables need defaults so `compose config`
  works without `.env`.
- Post-deploy hook paths are relative to `PLUGIN_COMPOSE_DIR`: `../scripts/...`.
- Inside `apply-tenants.sh`, tenant descriptors are read through the deployer's container path,
  while `tenant.sql` is bind-mounted into a temporary psql container from the **host** path
  `${POSTGRES_COMPOSE_DIR}/postgres`. The main Compose services still have no host bind mounts.
- The two GHCR packages must be public for infra-runner's GitHub App path.
- A signed image can cause a brief restart; this is a single-node cluster without automatic
  rollback. Promote a previously signed digest for image rollback.

## Tenants

`postgres/tenants/<app>.conf` holds only `EXTENSIONS="..."` and `CONNECTION_LIMIT=n`. The
whitelist parser in `scripts/lib/tenants.sh` never sources a descriptor. Names are kebab-case;
database/roles use snake_case. Every tenant runs through `postgres/tenant.sql` on every poll:

- `<db>_owner` owns database and `public` and runs migrations; `<db>_app` gets runtime DML by
  owner default privileges. Never add `GRANT ... ON ALL TABLES` to the recurring template;
  it would undo deliberate per-table `REVOKE` statements.
- Role/database creation uses psql `\gexec` because `CREATE DATABASE` cannot run in a transaction.
  Passwords are read with `\getenv`, not passed through `psql -v`.
- `REVOKE ALL ON DATABASE <db> FROM PUBLIC` enforces cross-tenant isolation. Any tenant can still
  connect to the stock `postgres` maintenance database unless it is separately restricted.
- Extension creation is conditional. Removing a descriptor or extension name never drops data.

## Backup and restore

`postgres-backup` uses busybox `crond`. `entrypoint.sh` freezes PATH/settings into
`/etc/backup.env` because cron does not inherit `/usr/local/bin`, where pg_dump lives.
`backup.sh` uses `set -o pipefail` so `pg_dumpall | gzip` failures cannot masquerade as success.
It rejects concurrent runs, writes private `.partial` files, and writes a `complete` marker only
after every dump succeeds. One tenant dump failure does not stop other tenants.

`/restore.sh <db> [<timestamp>|latest]` validates inputs and the dump before terminating that
database's connections. It uses `pg_restore --clean --if-exists --single-transaction`; do not
replace this with `DROP DATABASE` and `--create`, which can race tenant provisioning. Backups
live on local disk only; there is no PITR or off-site copy.

## Checks and local commands

```bash
docker compose -f docker/docker-compose.yml config --quiet  # no docker/.env needed
tests/config.sh                                  # secret parser failure paths
# CI supplies a throwaway pgvector/Postgres service and PG* / role-password env:
tests/apply-tenants.sh                           # twice for idempotence
tests/tenant-isolation.sh                        # owner/app grants and isolation
tests/backup-restore.sh                          # cron PATH and single-db round-trip
tests/compose-secret.sh                          # Docker proxy, secret and hook integration
tests/promote-images.sh                         # signed candidates before latest promotion
```

Shellcheck covers `scripts/*.sh`, `scripts/lib/*.sh`, `tests/*.sh`, and Docker entrypoints.
Buildah requires fully-qualified `FROM`, `--isolation=chroot`, and a configured storage
`runRoot` on the self-hosted runner. Never run `make build` on the server: it would create unsigned
images under deployer-managed tags. The server's first start goes through signature verification.
Local development may use `make build && make up`; use
`PSQL_IMAGE=ghcr.io/uye-ltd/postgres:latest make apply-tenants` for a locally built image.
