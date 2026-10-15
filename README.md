# infra-postgres

Postgres 18 + [pgvector](https://github.com/pgvector/pgvector) for the UYE server, deployed by
[infra-runner](https://github.com/uye-ltd/infra-runner)'s GitOps deployer.

One shared cluster, many tenants. Each service gets its own database here and owns everything
inside it: schema, migrations, per-database settings, and its own deploy. This repo owns only the
cluster and the tenants' boundaries: which databases exist, their roles and passwords, isolation,
extensions, and backups. Service authors start with [docs/tenant-contract.md](docs/tenant-contract.md).

Push to `main`. CI builds the images, signs them with cosign, and the deployer on the server
verifies the signature and rolls them out within a minute. There is no deploy job, no SSH step,
and no deploy credentials anywhere.

---

## How a change reaches production

```
git push main
   │
   ├─ CI: validate      compose config; every tenant applied twice against a throwaway
   │                    cluster (proves idempotence); tenant isolation checks;
   │                    backup → single-tenant restore round-trip; shellcheck
   │
   └─ CI: build         buildah build → push to GHCR → cosign sign BY DIGEST
      (self-hosted)     three images: postgres, postgres-init, pg-backup
                                   │
                                   ▼
      infra-runner deployer, polling GHCR every 60s
         1. new digest?
         2. cosign verify against POSTGRES_CERT_IDENTITY  ─── fails ──▶ no deploy, /health = 503
         3. docker compose up -d --no-deps <service>
         4. post-deploy hook: scripts/apply-tenants.sh
```

Signature verification is the gate. An image that CI did not sign is never deployed.

### What takes effect when

| You changed | Reaches the server via | Latency |
|---|---|---|
| `docker/postgres/Dockerfile`, `postgresql.conf` | image rebuild → signed → deployer recreates `postgres` | ~1 CI run + 60s |
| `docker/pg-backup/*` | image rebuild → deployer recreates `postgres-backup` | ~1 CI run + 60s |
| `postgres/tenants/*.conf`, `postgres/tenant.sql` | no rebuild; the `apply-tenants.sh` hook runs every poll cycle | 60s **after** the checkout cron pulls |
| a tenant's schema | the tenant's own repo and deploy — never this repo | — |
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
registration; `apply-tenants.sh` reads them out of the deployer's environment. That token's
policy must allow `read` on `secret/data/postgres/superuser` and `secret/data/postgres/tenants/*`.
Then:

```bash
docker compose up -d --no-deps deployer
```

---

## Tenants

A tenant is one service's database. It is declared by a few lines in
`postgres/tenants/<app>.conf`:

```bash
# postgres/tenants/billing.conf
EXTENSIONS="vector"     # created in the tenant's database; needs superuser, hence declared here
CONNECTION_LIMIT=20     # per-database cap; the default, so it may be omitted
```

The single template `postgres/tenant.sql` turns each descriptor into:

| Object | Name | Password in Vault | Can |
|---|---|---|---|
| database | `billing` | — | `REVOKE ALL … FROM PUBLIC`: no other tenant can connect |
| owner role | `billing_owner` | `secret/postgres/tenants/billing/owner` | owns the DB and `public`; runs migrations |
| runtime role | `billing_app` | `secret/postgres/tenants/billing/app` | DML on whatever the owner creates (default privileges) |

Everything inside the database is the service's business. See
[docs/tenant-contract.md](docs/tenant-contract.md) for that side.

### Adding one

```bash
VAULT_TOKEN=<admin-token> make new-tenant APP=billing EXTENSIONS="vector"
```

This writes `postgres/tenants/billing.conf` and two random passwords to Vault. Existing passwords
are reused, never rotated. Commit and push; the deployer provisions it on the next poll cycle
after the checkout cron runs. `make apply-tenants` does it immediately.

Every descriptor is re-applied on **every** poll cycle, so the template must stay idempotent. CI
enforces that by applying it twice, then checks the isolation guarantees
(`tests/tenant-isolation.sh`).

**Rotating a password:** `vault kv put secret/postgres/tenants/<app>/app password=…`. The hook
applies it within a cycle, so restart the service right after.

**Removing a tenant:** delete the `.conf`. The hook stops managing the database but never drops
anything; the actual `DROP` is a manual step, described in the contract.

---

## Backups

`postgres-backup` runs on a cron schedule (default 03:00 UTC daily) and writes one directory per
run into the `postgres-backups` volume:

```
/backups/20261013T030000Z/globals.sql.gz   roles and attributes (pg_dumpall --globals-only)
/backups/20261013T030000Z/billing.dump     pg_dump -Fc, one per tenant database
```

Runs older than `RETENTION_DAYS` (default 14) are pruned. If one database fails to dump, the
others are still written and the run exits non-zero.

```bash
make backup                                    # take one now
make backups                                   # list runs
make restore DB=billing [AT=20261013T030000Z]  # restore ONE tenant; prompts first
```

A restore terminates connections to that database and replays the dump with
`pg_restore --clean --if-exists --single-transaction`. The database is not dropped, so the result
is all-or-nothing and other tenants are never touched.

**Losing the server:** bootstrap a fresh one. The hook re-creates every tenant (empty) with its
passwords from Vault; then run `make restore DB=…` for each. Roles come from Vault and the
descriptors, so `globals.sql.gz` is only needed for forensics.

Files are written `.partial` and renamed on success, so a crash never leaves a truncated file that
looks restorable. Backups are on local disk only: no off-site copy, no PITR. Losing the host loses
the backups. Adding object-storage upload to `docker/pg-backup/backup.sh` is the natural next step.

---

## Make targets

| Target | Does |
|---|---|
| `make up` / `down` | start / stop the stack |
| `make build` | build images locally (first run only — a local build is unsigned) |
| `make status` / `logs` | `compose ps` / follow the postgres log |
| `make psql` | superuser shell |
| `make tenants` | tenant databases: owner, connection limit, live connections, size |
| `make backup` / `backups` / `restore DB=… [AT=…]` | backup operations |
| `make apply-tenants` | provision `postgres/tenants/*.conf` now |
| `make new-tenant APP=… [EXTENSIONS=…]` | register a new tenant |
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
