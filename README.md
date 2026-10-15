# infra-postgres

Postgres 18 + pgvector in one cluster with a database per service. This repository owns tenant databases, roles, isolation, extensions and local backups. Service schemas and migrations stay in their service repositories; see [the tenant contract](docs/tenant-contract.md).

## Release path

CI validates SQL, tenant isolation, backup/restore and configuration before building `postgres` and `pg-backup` images. It pushes SHA tags with OCI revision labels, signs their digests, verifies both signatures and only then promotes both digests to `latest`. CI has no server deployment credential.

The Ansible-installed executor at `/usr/local/libexec/uye-deploy` handles the pair as one release. It checks protected `main`, fast-forward history, SHA and latest tag agreement, exact cosign identity, image revision labels and both digests before starting either service. It uses fixed root-owned Compose manifests, checks health and runs an unprivileged tenant provision job without Docker access. A failed tenant blocks acceptance and is retried by the timer. A failed post-update health check restores the previous signed digest. The Dockerless poller only reports signatures; it cannot command deployment.

## Server secrets and tenant snapshots

Production passwords live under `/etc/uye-deploy/secrets/`, owned by root. The tenant job has access only to `postgres-tenants.env`; the executor reads the separate Postgres superuser secret to supply a Compose file secret. Passwords do not appear in Docker argv, container environment or inspect output. Root-owned SQL and tenant descriptor snapshots live under `/etc/uye-deploy/postgres/`. Ansible copies them from its control machine; the executor never reads the server checkout.

New tenant descriptors and SQL changes take effect after an Ansible run, then the next executor cycle. Seed secrets through the Ansible role. Updating the server checkout or running `make seed-tenant` there does not change the production snapshot. `docker/.env` and the local `make` commands remain for local development only.

Changing a password file alone does not rotate a live Postgres role. Coordinate rotation through Ansible and verify the service secret and the database role together. The local `make rotate-superuser` command is for the local Compose stack and is not the production procedure.

## First server setup

1. Protect `main`, require CI, merge the release through the user and wait for both public GHCR packages and signed promotion.
2. Complete `infra-ansible/playbooks/deployer-cutover.yml` for the existing services and verify the poller has no Docker API or server secrets.
3. Run `infra-ansible/playbooks/postgres.yml`. It verifies the release pair before creating the stable `postgres-net` and named volumes, deploys both services, applies tenant snapshots and requires a complete initial backup.
4. Verify authenticated health, tenant isolation, backup marker and a restore on a test database before declaring production ready.

Do not use the historical playbook that registered Postgres in the old deployer. Do not run `make build` on the server: it creates unsigned images.

## Tenant operations

Create a descriptor locally with `make new-tenant APP=billing EXTENSIONS="vector"`. The user merges it after CI; then rerun Ansible to copy the descriptor and seed its root-owned passwords. Share owner and app passwords through a secure operational channel. The executor reapplies tenant SQL every cycle and reports provision failure separately from Postgres health. Removing a descriptor never deletes a database or passwords. Local `make apply-tenants` still applies local development data.

## Backup and recovery

`postgres-backup` runs at 03:00 UTC by default and retains local copies for 14 days. Each complete run has cluster globals and one custom-format dump per tenant. `.partial` files and a `complete` marker distinguish failed runs. The first Ansible deployment takes an immediate full backup. Local commands remain `make backup`, `make backups`, and `make restore DB=billing AT=latest`. Production restore is an operator action after backup and isolation checks.

## Local checks

```bash
docker compose -f docker/docker-compose.yml config --quiet
tests/config.sh
tests/apply-tenants.sh
tests/tenant-isolation.sh
tests/backup-restore.sh
tests/compose-secret.sh
tests/promote-images.sh
```

CI supplies the disposable pgvector cluster for SQL tests. `tests/compose-secret.sh` needs a local Docker daemon and validates Compose secrets, provision, backup and restore without the retired deployer proxy.
