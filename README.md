# infra-postgres

Postgres 18 + pgvector in one cluster with a database per service. This repository owns tenant databases, roles, isolation, extensions and backups. Service schemas and migrations stay in their service repositories; see [the tenant contract](docs/tenant-contract.md).

## Release path

CI validates SQL, tenant isolation, backup/restore and configuration before building `postgres`, `pg-backup` and `pgbouncer` images. It pushes SHA tags with OCI revision labels, signs their digests, verifies all signatures and only then promotes all digests to `latest`. CI has no server deployment credential.

The Ansible-installed executor at `/usr/local/libexec/uye-deploy` handles the three images as one release. It checks protected `main`, fast-forward history, SHA and latest tag agreement, exact cosign identity, image revision labels and all digests before starting any service. It uses fixed root-owned Compose manifests, checks health and runs an unprivileged tenant provision job without Docker access. A failed tenant blocks acceptance and is retried by the timer. A failed post-update health check restores the previous signed digest.

## Server secrets and tenant snapshots

Production passwords live under `/etc/uye-deploy/secrets/`, owned by root. The tenant job has access only to `postgres-tenants.env`; the executor reads the separate Postgres superuser secret to supply a Compose file secret. Passwords do not appear in Docker argv, container environment or inspect output. Root-owned SQL and tenant descriptor snapshots live under `/etc/uye-deploy/postgres/`. Ansible copies them from its control machine; the executor never reads the server checkout.

New tenant descriptors and SQL changes take effect after an Ansible run, then the next executor cycle. Seed secrets through the Ansible role. Updating the server checkout or running `make seed-tenant` there does not change the production snapshot. `docker/.env` and the local `make` commands remain for local development only.

Changing the superuser password file alone does not rotate the live role. Tenant role passwords are reapplied by `tenant.sql` from the secret file on every executor cycle, so changing one there takes effect on the next cycle and breaks the service until its own secret is updated. Coordinate rotation through Ansible and verify the service secret and the database role together. The local `make rotate-superuser` command is for the local Compose stack and is not the production procedure.

## First server setup

1. Protect `main`, require CI, merge the release through the user and wait for all three public GHCR packages and signed promotion.
2. Run `infra-ansible/playbooks/postgres.yml`. It verifies the release group before creating the stable `postgres-net` and named volumes, deploys all three services, applies tenant snapshots and requires a complete initial backup.
3. Verify authenticated health, tenant isolation, backup marker and a restore on a test database before declaring production ready.

Do not use the historical playbook that registered Postgres in the old deployer. Do not run `make build` on the server: it creates unsigned images.

## Tenant operations

Create a descriptor locally with `make new-tenant APP=billing EXTENSIONS="vector"`. The user merges it after CI; then rerun Ansible to copy the descriptor and seed its root-owned passwords. Share owner and app passwords through a secure operational channel. The executor reapplies tenant SQL every cycle and reports provision failure separately from Postgres health. Removing a descriptor never deletes a database or passwords. Local `make apply-tenants` still applies local development data.

## Backup and recovery

`postgres-backup` runs at 03:00 UTC by default and retains local copies for 14 days. Each complete run has cluster globals and one custom-format dump per tenant. `.partial` files and a `complete` marker distinguish failed runs. The first Ansible deployment takes an immediate full backup. Local commands remain `make backup`, `make backups`, and `make restore DB=billing AT=latest`. Production restore is an operator action after backup and isolation checks.

The container can also copy every complete run, encrypted, to an S3 storage. This is off until its settings exist. [Offsite copies](docs/offsite-backup.md) describes the settings, the storage, the key pair, the restore on a new server and what a copy does not contain.

## Local checks

```bash
docker compose -f docker/docker-compose.yml config --quiet
tests/config.sh
tests/apply-tenants.sh
tests/tenant-isolation.sh
tests/backup-restore.sh
tests/offsite.sh
tests/compose-secret.sh
tests/promote-images.sh
```

CI supplies the disposable pgvector cluster for SQL tests. `tests/compose-secret.sh` needs a local Docker daemon and validates Compose secrets, provision, backup and restore. `tests/offsite.sh` needs Docker and `openssl` and takes about 90 seconds.
