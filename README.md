# infra-postgres

Postgres 18 + pgvector for one shared cluster with a separate database per service. This repo
owns database creation, roles, isolation, extensions, and local backups. Service schemas and
migrations belong in their own repos; see [the tenant contract](docs/tenant-contract.md).

## Release path

CI validates the stack and tenant boundary on PRs. On `main`, a self-hosted infra-runner job builds
`postgres` and `pg-backup` with Buildah, pushes immutable SHA tags, and cosign-signs their digests.
After both signatures verify, a promotion job points `latest` at the signed digests. The server's
infra-runner deployer polls GHCR, verifies the exact `ci.yml@refs/heads/main` identity, then
updates one Compose service at a time. No CI job has server deploy credentials.

The Postgres plugin waits for authenticated health after an image update and applies tenant
descriptors every poll. A failure makes the deployer's `/health` return 503. Backup has its own
plugin, processed after Postgres. A protected `main` with mandatory CI checks is required because
the server also pulls SQL, descriptors, and hook scripts directly from the checkout.

## Secrets

The server-only `docker/.env` is never committed. Ansible sets mode `0640` with a dedicated
`infra-postgres-secrets` group so the capability-limited deployer can read it through its
read-only mount. Ansible makes `docker/` setgid so secret rotation keeps the group. Local
bootstrap starts with mode `0600`. The file contains a 64-character
hex `POSTGRES_PASSWORD` plus two keys per tenant, for example:

```dotenv
POSTGRES_PASSWORD=<64 lowercase hex characters>
TENANT_BILLING_OWNER_PASSWORD=<64 lowercase hex characters>
TENANT_BILLING_APP_PASSWORD=<64 lowercase hex characters>
```

Docker Compose reads `POSTGRES_PASSWORD` from `.env` and supplies it as `/run/secrets/superuser_password`
to Postgres and backup. The password does not appear in either container's environment. Standalone
Compose secrets are files in containers, not encrypted Swarm secrets; the server and Docker API
must be trusted. Tenant passwords are read by the provisioning hook and sent to a short-lived psql
container through stdin, never through Docker command arguments or container configuration.

Changing `.env` alone does **not** rotate the live Postgres password. Use `make rotate-superuser`
on the server; it updates the database, `.env`, both containers, and takes a new backup. To rotate
a tenant role, replace its key in `.env`, let the hook apply it, and update the service's own secret.

## First server setup

1. Require CI on PRs to protected `main`. Merge the release and wait for both Buildah jobs and
   signed-digest promotion. Make the resulting `postgres` and `pg-backup` GHCR packages public.
2. From `infra-ansible`, run
   `ansible-playbook -i inventory/hosts.yml playbooks/postgres.yml`. It checks both cosign
   signatures before touching the runner, creates server-only passwords, grants the deployer
   group read access to `.env`, preserves all existing overlays when registering Postgres,
   checks `/health`, takes an initial backup, and installs the fast-forward-only checkout cron.
3. Check `make status` and `make backups` from `/home/ghrunner/infra-postgres`. The Ansible
   playbook fails if the deployer is unhealthy or no complete backup exists.

The deployer updates images, not the checkout. SQL and descriptor changes take effect after that
cron and the next poll; Compose/plugin changes also require recreating the deployer or affected
service. Image updates cause a brief Postgres restart; this is a single-node cluster.

## Tenant operations

Create a descriptor locally with `make new-tenant APP=billing EXTENSIONS="vector"`. Before merging
it, run `make seed-tenant APP=billing` on the server. The command adds missing passwords to
`docker/.env`, preserves existing ones, and prints no password values. Transfer the owner and app
passwords into the service's own environment or Compose secrets. After the PR reaches the server,
the hook creates the database and applies role grants. `make apply-tenants` runs it immediately.

Removing a descriptor never deletes a database. Follow the manual decommission procedure in the
tenant contract. Every cycle reapplies role passwords and the boundary, but it does not re-grant
access to existing tables; a deliberate per-table `REVOKE` persists.

## Backup and recovery

`postgres-backup` runs on `BACKUP_CRON` (default 03:00 UTC) and keeps runs for `RETENTION_DAYS`
(default 14). Each run contains `globals.sql.gz` and one custom-format dump per tenant database.
Files are private and written through `.partial` names; a `complete` marker identifies a run with
no failed dumps. Concurrent runs are rejected. Copies are on the local Docker volume only: loss
of the host loses them; there is no PITR or automatic failover.

```bash
make backup
make backups
make restore DB=billing AT=latest
```

Restore validates the database name, timestamp, and dump before terminating that database's
connections. It uses one transaction and leaves other tenants untouched. Stop the owning service
first. A server loss requires recreating secrets and roles, then restoring tenant dumps.

## Development and checks

`make build && make up` uses locally built, unsigned images. Never run `make build` on the server.
For local tenant application after building, use
`PSQL_IMAGE=ghcr.io/uye-ltd/postgres:latest make apply-tenants`; production defaults to the locally
verified `:verified` tag.

```bash
docker compose -f docker/docker-compose.yml config --quiet
tests/config.sh
tests/apply-tenants.sh
tests/tenant-isolation.sh
tests/backup-restore.sh
tests/compose-secret.sh  # requires Docker; exercises infra-runner's socket proxy
tests/promote-images.sh # checks signed-candidate promotion failure paths
```

The SQL tests need a throwaway pgvector/Postgres cluster and the documented PG* and role password
variables; CI supplies one. Docker Compose validation works without a `.env` file. Docker API
access is required for container tests.
