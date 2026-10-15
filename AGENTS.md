# AGENTS.md — infra-postgres

## Commits

Never run `git commit` or `git push`. Give the user a ready-to-use commit message after each meaningful change. The user commits manually.

## Ownership and delivery

Postgres 18 + pgvector, one cluster with one database per tenant. This repo owns tenant databases, owner/app roles, passwords, isolation, extensions and backups. Service schemas and migrations belong to service repositories. Keep `postgres/tenant.sql` and `docs/tenant-contract.md` aligned.

CI validates SQL, isolation and backup/restore, builds `postgres` and `pg-backup` images with OCI revision labels, signs both digests and promotes both to `latest` only after checks pass. Protected `main` and public GHCR packages are required. CI never SSHes to the server.

Production deployment is owned by `infra-ansible/roles/uye_deploy`, which copies root-owned SQL/descriptors from the Ansible control machine. The executor verifies both images as one release, deploys fixed Compose services, checks health and invokes an unprivileged host `psql` job for tenant provisioning. No Docker API, plugin descriptor, generic hook or server checkout is involved in tenant provision. A failure blocks release acceptance and is observable in executor status. A failed post-update health check restores the previous signed digest.

`deploy/*.plugin` and `deploy/docker-compose.infra-runner.yml` are retired and inert. Never restore the old overlay, secret group on the poller, or checkout mounts. `playbooks/postgres.yml` must be the new Ansible executor path; never register Postgres with the old deployer.

## Secrets and local commands

Production secrets are under `/etc/uye-deploy/secrets/`; only the tenant job group can read the tenant password file. The executor supplies the superuser password as a Compose file secret without placing it in Docker argv or inspect. `/etc/uye-deploy/postgres/` contains root-owned SQL and descriptor snapshots. Updates require Ansible. `docker/.env` and `make` targets remain for local development; `make seed-tenant` on the server checkout does not update production state.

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
tests/compose-secret.sh                          # local Compose secret, tenant and backup integration
tests/promote-images.sh                         # signed candidates before latest promotion
```

Shellcheck covers `scripts/*.sh`, `scripts/lib/*.sh`, `tests/*.sh`, and Docker entrypoints.
Buildah requires fully-qualified `FROM`, `--isolation=chroot`, and a configured storage
`runRoot` on the self-hosted runner. Never run `make build` on the server: it would create unsigned
unsigned images under production-style tags. The server's first start goes through signature verification.
Local development may use `make build && make up`; use
`PSQL_IMAGE=ghcr.io/uye-ltd/postgres:latest make apply-tenants` for a locally built image.
