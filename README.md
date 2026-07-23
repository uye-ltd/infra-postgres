# infra-postgres

Postgres 18 + [pgvector](https://github.com/pgvector/pgvector) for the UYE server, deployed by
[infra-runner](https://github.com/uye-ltd/infra-runner)'s GitOps deployer.

Push to `main`. CI builds the images, signs them with cosign, and the deployer on the server
verifies the signature and rolls them out within a minute. There is no deploy job, no SSH step,
and no deploy credentials anywhere.

---

## How a change reaches production

```
git push main
   │
   ├─ CI: validate      compose config; every postgres/roles/*.sql applied twice
   │                    against a throwaway cluster (proves idempotence); shellcheck
   │
   └─ CI: build         buildah build → push to GHCR → cosign sign BY DIGEST
      (self-hosted)     three images: postgres, postgres-init, pg-backup
                                   │
                                   ▼
      infra-runner deployer, polling GHCR every 60s
         1. new digest?
         2. cosign verify against POSTGRES_CERT_IDENTITY  ─── fails ──▶ no deploy, /health = 503
         3. docker compose up -d --no-deps <service>
         4. post-deploy hook: scripts/apply-roles.sh
```

Signature verification is the gate. An image that CI did not sign is never deployed.

### What takes effect when

| You changed | Reaches the server via | Latency |
|---|---|---|
| `docker/postgres/Dockerfile`, `postgresql.conf` | image rebuild → signed → deployer recreates `postgres` | ~1 CI run + 60s |
| `docker/pg-backup/*` | image rebuild → deployer recreates `postgres-backup` | ~1 CI run + 60s |
| `postgres/roles/*.sql` | no rebuild; the `apply-roles.sh` hook runs every poll cycle | 60s **after** the checkout cron pulls |
| `docker/docker-compose.yml`, `docker/.env`, `deploy/*.plugin` | the on-server git checkout only | needs the checkout cron, then a manual `make up` |

The deployer updates **images**, never the checkout. A cron keeps the clone fresh:

```
*/5 * * * * git -C /home/ghrunner/infra-postgres pull --ff-only origin main
```

---

## Architecture

Three services, defined in `docker/docker-compose.yml` under compose project `infra-postgres`:

| Service | Image | Managed by | Networks |
|---|---|---|---|
| `postgres-init` | `ghcr.io/uye-ltd/postgres-init` | one-shot, `make up` | `vault-net` |
| `postgres` | `ghcr.io/uye-ltd/postgres` | **deployer** | `postgres-net` |
| `postgres-backup` | `ghcr.io/uye-ltd/pg-backup` | **deployer** | `postgres-net` |

Applications join `postgres-net` as `external: true` and connect to host `postgres` on port 5432.
The host port is bound to `127.0.0.1` only.

### Where the password comes from

No database password is stored in this repo or in `docker/.env`. The only credentials on the
server are a Vault AppRole `role_id` / `secret_id`.

```
postgres-init  ──AppRole──▶  Vault (vault-net)
      │                      reads secret/postgres/superuser
      │
      └── writes ──▶ postgres-secrets volume (/run/secrets/superuser_password, 0400, uid 999)
                              │
                     postgres reads it via POSTGRES_PASSWORD_FILE
```

`postgres` never joins `vault-net`. The handoff is a named volume rather than a bind mount or a
compose secret, because the deployer cannot resolve host paths — see the constraints below.

`POSTGRES_PASSWORD_FILE` is consumed only by `initdb`, on the first boot of an empty volume.
After that the password lives in the cluster, so a stale file after a redeploy is harmless.

### Constraints worth knowing before you edit anything

**No service in `docker/docker-compose.yml` may declare a host bind mount.** The deployer runs
`docker compose` from inside its own container, so a relative bind path resolves against the
deployer's filesystem, not the host. That is why `postgresql.conf` is baked into the image and
why `postgres-init` is a built image rather than a bind-mounted script.

**One `.plugin` descriptor drives exactly one image and one service.** Hence `deploy/postgres.plugin`
*and* `deploy/pg-backup.plugin`.

**`PLUGIN_COMPOSE_DIR` must hold both `docker-compose.yml` and `.env`.** The deployer invokes
compose with no `-f` and no `--env-file`, relying on discovery. It points at `docker/`.

**The cosign identity ends in `ci.yml`**, not `deploy.yml` — signing happens in CI.

**The GHCR packages must be public.** The deployer authenticates as a GitHub App, and App
installation tokens cannot pull private GHCR packages.

---

## First-time server setup

Prerequisites, in order:

1. `infra-vault` is deployed and unsealed (it creates `vault-net`).
2. Seed the superuser password, with an admin token:
   ```bash
   vault kv put secret/postgres/superuser password="$(openssl rand -base64 32)"
   ```
3. Create the AppRole, from the `infra-vault` checkout:
   ```bash
   VAULT_TOKEN=<admin-token> ./scripts/new-app-role.sh postgres
   ```
4. Make the three GHCR packages public: `postgres`, `postgres-init`, `pg-backup`.

Then, **as the `ghrunner` user** (the install path is load-bearing — `infra-runner` reaches this
repo as `../infra-postgres/...`):

```bash
curl -fsSL https://raw.githubusercontent.com/uye-ltd/infra-postgres/main/scripts/bootstrap.sh | bash
```

It clones to `~/infra-postgres`, creates `docker/.env`, and stops so you can paste in
`VAULT_ROLE_ID` and `VAULT_SECRET_ID`. Re-run it to pull the signed images and start the stack.

### Registering with the deployer

In `infra-runner`'s `.env` — **append** to `COMPOSE_FILE`, never replace it, or the vault and
portainer overlays are silently unregistered:

```bash
COMPOSE_FILE=docker-compose.yml:docker-compose.override.yml:../infra-vault/docker-compose.infra-runner.yml:../infra-portainer/deploy/docker-compose.infra-runner.yml:../infra-postgres/deploy/docker-compose.infra-runner.yml
POSTGRES_COMPOSE_DIR=/home/ghrunner/infra-postgres
POSTGRES_CERT_IDENTITY=https://github.com/uye-ltd/infra-postgres/.github/workflows/ci.yml@refs/heads/main
POSTGRES_NET=postgres-net
```

`VAULT_TOKEN`, `VAULT_ADDR` and `VAULT_NET` are already present from the infra-vault
registration; `apply-roles.sh` reads them out of the deployer's environment. Then:

```bash
docker compose up -d --no-deps deployer
```

---

## Adding an application database

```bash
VAULT_TOKEN=<admin-token> make new-role APP=myapp
```

This writes a random password to `secret/postgres/roles/myapp` and generates
`postgres/roles/myapp.sql` from the `app-example.sql` template. Review it, commit, push. The
deployer applies it on the next poll cycle after the checkout cron runs; `make apply-roles` does
it immediately.

The application then reads its own password from Vault and connects to
`postgresql://myapp:<password>@postgres:5432/myapp` from a container on `postgres-net`.

Every role file is re-applied on **every** poll cycle, so all of it must stay idempotent. CI
enforces this by applying each file twice against a throwaway cluster.

`app-example.sql` is a template and is skipped by `apply-roles.sh`.

---

## Backups

`postgres-backup` runs `pg_dumpall --clean --if-exists | gzip` on a cron schedule into the
`postgres-backups` volume, then prunes anything older than `RETENTION_DAYS`. Defaults: 03:00 UTC
daily, 14 days.

```bash
make backup                                    # take one now
make backups                                   # list them
make restore FILE=/backups/uye-<ts>.sql.gz     # destructive; prompts first
```

Dumps are written to `<name>.sql.gz.partial` and renamed on success, so a crash never leaves a
truncated file that looks restorable.

These are cluster-wide logical dumps to local disk. There is no off-site copy and no
point-in-time recovery — losing the host loses the backups. Adding object-storage upload to
`docker/pg-backup/backup.sh` is the natural next step.

---

## Make targets

| Target | Does |
|---|---|
| `make up` / `down` | start / stop the stack |
| `make build` | build images locally (first run only — a local build is unsigned) |
| `make status` / `logs` | `compose ps` / follow the postgres log |
| `make psql` | superuser shell |
| `make backup` / `backups` / `restore FILE=…` | backup operations |
| `make apply-roles` | sync `postgres/roles/*.sql` now |
| `make new-role APP=…` | stage a new application role |
| `make rotate-secrets` | re-read the superuser password from Vault into the volume |

---

## Local development

You need a Vault reachable on a network named `vault-net`. Point `docker/.env` at it, then:

```bash
make build && make up
make psql   # SELECT extversion FROM pg_extension WHERE extname = 'vector';
```

`make build` produces unsigned images carrying the `ghcr.io/uye-ltd/*` tags. Never do this on the
server: the deployer would refuse them, and `docker compose pull` is the supported path there.
