# AGENTS.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commits

After each sufficiently large, meaningful change, stop and give the user a ready-to-use commit
message that summarizes the completed work. Do not run `git commit`; the user commits manually.

## What this repo is

Postgres 18 + pgvector for the UYE server: **one shared cluster, many tenants.** Each service
owns its own database (schema, migrations, per-DB settings, deploy) from its own repo. This repo
owns only the cluster and the tenant *boundary*: which databases exist, their two roles and
passwords, isolation, extensions, backups. Never add a service's schema or migrations here. The
service-side interface is `docs/tenant-contract.md`; keep it in sync with `postgres/tenant.sql`.

It is deployed by a **pull-based GitOps deployer that
lives in a different repo** ([infra-runner](https://github.com/uye-ltd/infra-runner)). Sibling
repos on the same scheme: `infra-vault`, `infra-portainer`.

**CI never deploys.** It builds three images with Buildah on a self-hosted runner, pushes them to
GHCR, and cosign-signs them by digest. The deployer on the server polls GHCR every 60s, verifies
each signature against this repo's `ci.yml` OIDC identity, and runs
`docker compose --project-name infra-postgres --project-directory <dir> up -d --no-deps <service>`.
A signature it cannot verify is never deployed, and the deployer's `/health` goes 503.

There is no deploy job, no SSH step, and no deploy credentials in GitHub.

## Commands

```bash
make up | down            # start / stop the whole stack
make build               # build images locally — FIRST RUN ONLY, see "local builds" below
make status | logs       # compose ps / follow the postgres log
make psql                # superuser shell

make tenants             # tenant DBs: owner, conn limit, live conns, size
make apply-tenants       # provision postgres/tenants/*.conf into the cluster now
VAULT_TOKEN=<admin> make new-tenant APP=billing EXTENSIONS="vector"   # register a tenant

make backup              # take a backup run now, outside the cron schedule
make backups             # list runs
make restore DB=billing [AT=<ts>]   # restore ONE tenant DB; DESTRUCTIVE for it, prompts first
make rotate-secrets      # re-read the superuser password from Vault into the volume
```

Validate the way CI does, before pushing:

```bash
docker compose -f docker/docker-compose.yml config >/dev/null   # must pass with NO .env present
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x \
  scripts/*.sh scripts/lib/*.sh tests/*.sh docker/*/entrypoint.sh docker/pg-backup/*.sh
```

Tests are shell scripts in `tests/`, run by CI's `validate` job against a throwaway
`pgvector/pgvector:pg18` service container, in this order (each depends on the previous):

```bash
export PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres PGPASSWORD=ci-password \
       OWNER_PASSWORD=ci-owner-password APP_PASSWORD=ci-app-password
tests/apply-tenants.sh      # synthetic ci-alpha/ci-beta + every real .conf, applied TWICE (idempotence)
tests/tenant-isolation.sh   # owner can migrate; app can DML only; nobody reaches another tenant
tests/backup-restore.sh     # builds pg-backup, backs up under `env -i`, restores ci_alpha alone
```

Locally, `backup-restore.sh` needs `BACKUP_TEST_NETWORK`/`BACKUP_TEST_PGHOST`/`BACKUP_TEST_PGPORT`
pointing the backup container at the cluster (CI uses the host network).

## Architecture

Three services in `docker/docker-compose.yml`, compose project `infra-postgres`:

| Service | Image | Managed by | Networks |
|---|---|---|---|
| `postgres-init` | `ghcr.io/uye-ltd/postgres-init` | one-shot, `make up` / bootstrap | `vault-net` (external) |
| `postgres` | `ghcr.io/uye-ltd/postgres` | **deployer** | `postgres-net` |
| `postgres-backup` | `ghcr.io/uye-ltd/pg-backup` | **deployer** | `postgres-net` |

Applications join `postgres-net` as `external: true` and connect to host `postgres:5432`. The host
port is bound to `127.0.0.1` only.

### The secret handoff

No database password exists in this repo or in `docker/.env` — only a Vault AppRole
`role_id`/`secret_id`. `postgres-init` authenticates to Vault, reads `secret/postgres/superuser`,
and writes it to the `postgres-secrets` volume as `/run/secrets/superuser_password`
(mode 0400, owned by uid 999 = the `postgres` user). `postgres` reads it via
`POSTGRES_PASSWORD_FILE` and never joins `vault-net`.

`POSTGRES_PASSWORD_FILE` is consumed only by `initdb`, on the first boot of an empty volume. After
that the password lives in the cluster, so a stale file after a redeploy is harmless — which is
why the deployer's `--no-deps` recreate (which skips `postgres-init`) is safe.

The password does sit at rest in a Docker named volume. That is a deliberate trade, no weaker than
`infra-vault` keeping `VAULT_UNSEAL_KEY` in its `docker/.env`.

## Constraints — read before editing

These are not style preferences. Each one is load-bearing, and violating it breaks deployment in a
way that is invisible locally.

**1. No service in `docker/docker-compose.yml` may declare a host bind mount.**
The deployer runs `docker compose` from *inside its own container*, so a relative bind path
resolves against the deployer's filesystem, not the host. Consequences you must preserve:
- `postgresql.conf` is `COPY`ed into the postgres image, not mounted.
- `postgres-init` is a built image, not a bind-mounted script.
- All state and secrets live in named volumes (`postgres-data`, `postgres-backups`, `postgres-secrets`).

Verify after any compose change:
```bash
docker compose -f docker/docker-compose.yml config --format json \
  | python3 -c "import sys,json; [print(s,[v for v in d.get('volumes',[]) if v['type']=='bind']) for s,d in json.load(sys.stdin)['services'].items()]"
```

**2. One `.plugin` descriptor drives exactly one image and one service.**
`run_plugins()` in `infra-runner/deployer/entrypoint.sh` sources a single `PLUGIN_IMAGE` and
`PLUGIN_COMPOSE_SERVICE` per file. That is why there are two: `deploy/postgres.plugin` and
`deploy/pg-backup.plugin`. A third deployer-managed service needs a third descriptor, mounted into
`/plugins/` by `deploy/docker-compose.infra-runner.yml`.

**3. `PLUGIN_COMPOSE_DIR` must hold both `docker-compose.yml` and the server's `.env`.**
The deployer invokes compose with no `-f` and no `--env-file`, relying on discovery. It points at
`docker/`. Every variable in the compose file therefore needs a `${VAR:-default}`, or CI's
`compose config` (which runs with no `.env`) fails.

**4. Post-deploy hook paths are relative to `PLUGIN_COMPOSE_DIR`.**
Hence `PLUGIN_POST_DEPLOY_0_SCRIPT=../scripts/apply-tenants.sh` — `../` climbs out of `docker/`.

**5. Inside a hook, `docker run -v` source paths are resolved on the HOST.**
`apply-tenants.sh` enumerates descriptors through its container-side path (`/workspace-postgres/...`)
but bind-mounts `postgres/tenant.sql` from `${POSTGRES_COMPOSE_DIR}` (the host path, from
`infra-runner`'s `.env`).
Same pattern as `infra-vault/scripts/apply-policies.sh`.

**6. The cosign identity ends in `ci.yml`, not `deploy.yml`.** Signing happens in CI.

**7. The GHCR packages must be public.** The deployer authenticates as a GitHub App, and App
installation tokens cannot pull private GHCR packages.

## What takes effect when

| Changed | Path to the server | Latency |
|---|---|---|
| `docker/postgres/*`, `postgresql.conf` | rebuild → sign → deployer recreates `postgres` | 1 CI run + 60s |
| `docker/pg-backup/*` | rebuild → deployer recreates `postgres-backup` | 1 CI run + 60s |
| `postgres/tenants/*.conf`, `postgres/tenant.sql` | **no rebuild**; the `apply-tenants.sh` hook runs every poll cycle | 60s, *after* the checkout cron |
| `docker-compose.yml`, `.env`, `deploy/*.plugin` | the on-server git checkout only | checkout cron, then a manual `make up` |

The deployer updates **images**, never the checkout. A cron (`*/5`) keeps the clone at
`/home/ghrunner/infra-postgres` fresh. That install path is load-bearing: `infra-runner`'s
`COMPOSE_FILE` reaches this repo as `../infra-postgres/...`.

## Tenants

A tenant is declared by `postgres/tenants/<app>.conf` (kebab-case name = the service repo) holding
only `EXTENSIONS="..."` and `CONNECTION_LIMIT=n`. `scripts/lib/tenants.sh` (`tenant_load`) parses it
against a key whitelist (it is never `source`d) and is shared by the hook, `new-tenant.sh` and CI.
Every tenant goes through the **one** template `postgres/tenant.sql`, never per-tenant SQL.

Per tenant `<db>` (snake_case of the name):
- `<db>_owner` owns the database and `public`; the service runs migrations as it.
- `<db>_app` is the runtime role: `CONNECT` + DML via
  `ALTER DEFAULT PRIVILEGES FOR ROLE <db>_owner`. It cannot change the schema.
- Passwords live at `secret/postgres/tenants/<app>/{owner,app}` (field `password`). They are two
  paths so a service's runtime policy can exclude the owner password.

The template runs on **every** poll cycle, so every statement must be idempotent:

- `CREATE ROLE` / `CREATE DATABASE` have no `IF NOT EXISTS`, and `CREATE DATABASE` cannot run in a
  transaction or a `DO` block. The template uses `SELECT format(...) WHERE NOT EXISTS (...)\gexec`.
- Non-secret inputs arrive as `psql -v`; passwords arrive as `OWNER_PASSWORD`/`APP_PASSWORD` env
  vars read with `\getenv`, never via `-v`, which would put them in the host's process list. The
  hook passes them to `docker run` **by name** (`-e VAR`), for the same reason.
- `ALTER ROLE ... PASSWORD` is unconditional, so rotating the Vault secret propagates next cycle.
- **Do not add `GRANT ... ON ALL TABLES` to the template.** Re-granting every cycle would undo a
  tenant's deliberate per-table `REVOKE`. Default privileges are the only grant path.
- `CREATE EXTENSION` is emitted only for missing extensions, which keeps a NOTICE out of the
  deployer log every 60s. Removing a name from `EXTENSIONS` never drops the extension.
- Removing a `.conf` never drops anything. Decommissioning is manual (see the contract).

The hook reads every secret of the cycle through **one** Vault container (a `sh -s` script on
stdin, paths as args, `path<TAB>password` out), then runs one psql container per tenant. The
deployer's `VAULT_TOKEN` needs read on `secret/data/postgres/tenants/*`. That policy lives in
infra-vault.

Cross-tenant isolation comes from `REVOKE ALL ON DATABASE <db> FROM PUBLIC`. Note that any tenant
role can still connect to the `postgres` maintenance database — that is stock Postgres
(`CONNECT` on `postgres` is granted to `PUBLIC`) and is not something this repo changes.

## Backups

`postgres-backup` runs `backup.sh` on a busybox `crond` schedule. Each run is a directory
`/backups/<ts>/` holding `globals.sql.gz` (`pg_dumpall --globals-only`) and one `<db>.dump`
(`pg_dump -Fc`) per non-template database except `postgres`. One failing database does not stop
the others; the run exits 1 at the end. Run directories are pruned past `RETENTION_DAYS`. Local
disk only: no off-site copy, no PITR.

`/restore.sh <db> [<ts>|latest]` (in the image; `make restore` wraps it with a confirmation)
terminates the database's backends and runs
`pg_restore --clean --if-exists --single-transaction --exit-on-error`. It deliberately does **not**
`DROP DATABASE` + `--create`: the hook would re-create an empty database in the gap, and the
restore would no longer be atomic. Roles are never restored from a dump; they come from Vault and
the descriptors.

`entrypoint.sh` with arguments writes `/etc/backup.env` and `exec`s them instead of crond. That is
how `tests/backup-restore.sh` runs `env -i /bin/sh /backup.sh`.

Traps already handled in `docker/pg-backup/` that you must not regress:

- **`crond` gives jobs a `PATH` that excludes `/usr/local/bin`**, where `pg_dump` lives. The
  entrypoint freezes the image's `PATH` into `/etc/backup.env`, which `backup.sh` and `restore.sh`
  source. Without it, a manual `docker exec /backup.sh` succeeds while every *scheduled* backup
  dies with `not found`. CI covers it; on the server:
  ```bash
  docker exec postgres-backup env -i /bin/sh -c '/backup.sh'
  ```
- **`set -o pipefail` is required** or a `pg_dumpall` failure is masked by `gzip`'s exit 0 and a
  truncated dump gets renamed into place. shellcheck flags it as non-POSIX (`SC3040`); the alpine
  base is busybox ash, which supports it. The suppression is deliberate.

Every file is written `.partial` and renamed on success.

## Buildah gotchas (self-hosted runner)

- `FROM` must be **fully qualified** (`docker.io/...`). Buildah refuses short names that aren't in
  the shortname alias table; Docker would silently assume `docker.io`.
- CI writes `/etc/containers/storage.conf` with `runRoot` set. The runner image bakes
  `graphRoot=/kaniko` but omits `runRoot`, and containers/storage fails at library init before any
  CLI flag applies.
- Builds pass `--isolation=chroot`. There is no Docker daemon in the runner.
- Images are signed **by digest**, never by tag.

## Local builds

`make build` produces unsigned images carrying the `ghcr.io/uye-ltd/*` tags. That is fine on a
laptop. **Never do it on the server**: the deployer would refuse the unsigned image, and
`docker compose pull` is the supported path there. `scripts/bootstrap.sh` pulls rather than builds
for exactly this reason.

Local work needs a Vault reachable on a network named `vault-net`, an AppRole in `docker/.env`,
and `secret/postgres/superuser` seeded.
