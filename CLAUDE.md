# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

Postgres 18 + pgvector for the UYE server. It is deployed by a **pull-based GitOps deployer that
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

make apply-roles         # sync postgres/roles/*.sql into the cluster now
VAULT_TOKEN=<admin> make new-role APP=myapp   # stage a new app role + database

make backup              # take a dump now, outside the cron schedule
make backups             # list dumps
make restore FILE=/backups/uye-<ts>.sql.gz    # DESTRUCTIVE, prompts first
make rotate-secrets      # re-read the superuser password from Vault into the volume
```

Validate the way CI does, before pushing:

```bash
docker compose -f docker/docker-compose.yml config >/dev/null   # must pass with NO .env present
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable \
  scripts/*.sh docker/postgres-init/entrypoint.sh docker/pg-backup/*.sh
```

There is no test suite. CI's `validate` job is the test: it applies every `postgres/roles/*.sql`
**twice** against a throwaway `pgvector/pgvector:pg18` service container, which is what enforces
idempotence.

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
Hence `PLUGIN_POST_DEPLOY_0_SCRIPT=../scripts/apply-roles.sh` — `../` climbs out of `docker/`.

**5. Inside a hook, `docker run -v` source paths are resolved on the HOST.**
`apply-roles.sh` enumerates role files through its container-side path (`/workspace-postgres/...`)
but bind-mounts them from `${POSTGRES_COMPOSE_DIR}` (the host path, from `infra-runner`'s `.env`).
Same pattern as `infra-vault/scripts/apply-policies.sh`.

**6. The cosign identity ends in `ci.yml`, not `deploy.yml`.** Signing happens in CI.

**7. The GHCR packages must be public.** The deployer authenticates as a GitHub App, and App
installation tokens cannot pull private GHCR packages.

## What takes effect when

| Changed | Path to the server | Latency |
|---|---|---|
| `docker/postgres/*`, `postgresql.conf` | rebuild → sign → deployer recreates `postgres` | 1 CI run + 60s |
| `docker/pg-backup/*` | rebuild → deployer recreates `postgres-backup` | 1 CI run + 60s |
| `postgres/roles/*.sql` | **no rebuild**; the `apply-roles.sh` hook runs every poll cycle | 60s, *after* the checkout cron |
| `docker-compose.yml`, `.env`, `deploy/*.plugin` | the on-server git checkout only | checkout cron, then a manual `make up` |

The deployer updates **images**, never the checkout. A cron (`*/5`) keeps the clone at
`/home/ghrunner/infra-postgres` fresh. That install path is load-bearing: `infra-runner`'s
`COMPOSE_FILE` reaches this repo as `../infra-postgres/...`.

## Roles and databases

`postgres/roles/<app>.sql` is applied on **every** deployer poll cycle, so every statement must be
idempotent and safe to re-run forever. The mechanics that make that work:

- `CREATE ROLE` / `CREATE DATABASE` have no `IF NOT EXISTS`, and `CREATE DATABASE` cannot run in a
  transaction or a `DO` block. The files use `SELECT '<ddl>' WHERE NOT EXISTS (...)\gexec`.
- The password arrives through the `APP_PASSWORD` env var, read with psql's `\getenv` — never via
  `-v app_password=...`, which would expose it in the host's process list.
- `ALTER ROLE ... PASSWORD` is unconditional, so rotating the Vault secret propagates next cycle.
- `app-example.sql` is a template. `apply-roles.sh` skips it (`SKIP_ROLES`); CI still applies it,
  which is how the template stays honest.

Cross-tenant isolation comes from `REVOKE ALL ON DATABASE <app> FROM PUBLIC`. Note that any app
role can still connect to the `postgres` maintenance database — that is stock Postgres
(`CONNECT` on `postgres` is granted to `PUBLIC`) and is not something this repo changes.

## Backups

`postgres-backup` runs `pg_dumpall --clean --if-exists | gzip` on a busybox `crond` schedule into
the `postgres-backups` volume, then prunes past `RETENTION_DAYS`. Local disk only: no off-site
copy, no PITR.

Two traps, both already handled in `docker/pg-backup/`, that you must not regress:

- **`crond` gives jobs a `PATH` that excludes `/usr/local/bin`**, where `pg_dumpall` lives. The
  entrypoint freezes the image's `PATH` into `/etc/backup.env`, which `backup.sh` sources. Without
  it, a manual `docker exec /backup.sh` succeeds while every *scheduled* backup dies with
  `pg_dumpall: not found`. Regression test:
  ```bash
  docker exec postgres-backup env -i /bin/sh -c '/backup.sh'
  ```
- **`set -o pipefail` is required** or a `pg_dumpall` failure is masked by `gzip`'s exit 0 and a
  truncated dump gets renamed into place. shellcheck flags it as non-POSIX (`SC3040`); the alpine
  base is busybox ash, which supports it. The suppression is deliberate.

Dumps are written `.partial` and renamed on success.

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
