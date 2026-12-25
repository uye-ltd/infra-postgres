# Tenant contract for service repositories

infra-postgres owns one Postgres 18 + pgvector cluster. Each service owns its database schema,
migrations, data, application deploy, and connection settings. This repo owns the database's
existence, two roles, passwords, isolation, extensions, connection limit, and local backup.

## Ownership rules

- **Own roles.** Each application has at least one database role of its own. Never share a role
  or its password between applications, including for read-only access.
- **Single writer.** Each application has at least one database or schema dedicated to its
  writes. Every entity (table, sequence, etc.) has exactly one writing application; any number of
  applications may read it. The owner and app roles of one tenant count as one writer.

Cross-tenant access is closed by default. To admit a reader, the writing service grants read
access to the reader's own role in a migration run as the owner. The reader must already be
provisioned as a tenant. For example, to let `reports` read one table in `billing`:

```sql
GRANT CONNECT ON DATABASE billing TO reports_app;
GRANT USAGE ON SCHEMA public TO reports_app;
GRANT SELECT ON invoices TO reports_app;
```

The `uyecast` tenant reads the schema `published` of `uyecat` as `uyecast_app`, through
`pgbouncer:6432/uyecat`. uyecat's own migration, run as `uyecat_owner`, grants `CONNECT` on the
database, `USAGE` on the schema and `SELECT` on its views; this repository grants nothing. The
`uyecast` tenant must be provisioned first: without the role the migration grants nothing and still
succeeds, and its grants then have to be applied again (`docs/published.md` in uyecat). The reader
shares the `uyecat` database's backend and connection limits with `uyecat_app`. uyecat's functions
need PostgreSQL 17 or later.

Never grant another application's role write or DDL privileges. To change another application's
data, call that application instead of writing to its tables.

## Request a database

Create a PR containing `postgres/tenants/<app>.conf`, generated with:

```bash
make new-tenant APP=billing EXTENSIONS="vector"
```

The name is kebab-case and matches the service repo. SQL names replace hyphens with underscores.
After merging, an operator runs the Ansible Postgres playbook. It snapshots the descriptor and
seeds these root-owned `/etc/uye-deploy/secrets/postgres-tenants.env` keys without displaying values:

| Key | Role | Use |
|---|---|---|
| `TENANT_BILLING_OWNER_PASSWORD` | `billing_owner` | Schema migrations |
| `TENANT_BILLING_APP_PASSWORD` | `billing_app` | Runtime queries |

The unprivileged tenant job creates `billing` within one executor cycle after the Ansible snapshot update. The service
owner receives its two passwords through a secure operational channel and stores them in that
service's own env or Compose secrets. Do not commit passwords or copy the superuser password into
a service repo.

## Connect and migrate

Join the shared `postgres-net` network. For pooled runtime queries use `pgbouncer:6432/billing` with
`billing_app`. Use `postgres:5432/billing` with `billing_owner` for migrations and owner tooling.
The Postgres host port is bound to `127.0.0.1`. PgBouncer has no published host port. The app
role gets DML on tables and sequences created by the owner through default privileges, but it
cannot change the schema. Neither role can connect to another tenant database unless its owner
grants read access (see [Ownership rules](#ownership-rules)).

Run migrations in the service image's startup path, before the application starts. the executor
recreates a service with `docker compose up -d --no-deps <service>`, so a separate `depends_on`
migration container will not run during an image update. Use migration locking and make schema
changes compatible with the previous image during a restart.

For a service using Compose, keep the owner and app passwords in distinct secrets so the runtime
process can receive only the app secret when migrations run under another identity. A service
that needs both at startup may read both files, run migrations as `billing_owner`, then launch its
runtime process with the app password. Build its DSNs from the secret values at startup.

### Exception: Keycloak

Keycloak creates and migrates its schema itself, with the same credentials it uses at runtime,
and holds session-level locks while it migrates. It therefore runs as `keycloak_owner` on
`postgres:5432/keycloak`, not through PgBouncer. Its pool is 15 connections, below the tenant's
`CONNECTION_LIMIT=20`; the rest covers the pooler's tenant check and owner tooling.

`keycloak_app` exists because the template always creates both roles. Keycloak does not use it,
and only the PgBouncer check logs in with it. The exception does not extend to other services:
one that can run migrations separately uses its app role at runtime.

## Deploy and operate PgBouncer

PgBouncer uses transaction pooling. Keep session-level advisory locks, `LISTEN` and other
session-scoped operations on direct connections. Prepared statements created through the
driver protocol are supported. Each database and each role can occupy up to eight backend
connections. The pooler accepts up to 100 clients and waits up to 15 seconds for a backend.

- Run `make build && make up`, then `make apply-tenants && make up-pooler` for local development.
  Rerun the last two targets after changing a local app password.
- In production, first run Ansible's `playbooks/postgres.yml` with
  `uye_deploy_postgres_pgbouncer_runtime_enabled: false`. Verify the accepted release contains
  all three digests. Check pooled read/write transactions with the service images and their
  deployed driver versions before switching.
- Set `uye_deploy_postgres_pgbouncer_runtime_enabled: true` in inventory and run
  `playbooks/uye-deploy.yml` for Uyepress, uyeradio, uyecast, Lexikon, proxy-service and uye-gate.
  Verify a
  DB-backed request for each application. If a check fails, set the flag back to `false` and rerun the
  playbook to restore the direct runtime DSNs. Use the existing signed service images both ways.
- Rotate app passwords through the Ansible-managed tenant secret. The Postgres playbook
  regenerates the pooler's file from the app keys, reapplies SQL, then reloads and tests the pooler.
  Recreate affected clients with the updated password. A reload does not disconnect sessions
  that already authenticated. Check `SHOW POOLS` on the local admin socket for queue growth.

## Privileges and extensions

`billing_owner` owns the database and `public` schema. It can create, alter and drop objects in
its database and set per-database options. `billing_app` has `CONNECT`, schema usage, and default
table, sequence and function privileges for objects **created by the owner**. A table created by
another role will not inherit those grants.

If migrations create another schema, grant `USAGE` on it to the app role; default table
privileges do not grant schema usage. To hide one owner-created table, revoke its app grants in
a migration. The tenant job does not restore grants on existing tables.

Request an extension or a new connection limit by editing the tenant `.conf`. Extensions are
created only if missing; removing an extension from the file does not drop it. `uyecast` declares
`btree_gist` although it is trusted: its migration's `CREATE EXTENSION IF NOT EXISTS` then does
nothing, and the extension belongs to the superuser, so a migration run as `uyecast_owner` cannot
drop it. The cluster's
`max_connections` is 100, so keep service pool sizes below their database limit.

## Backup, restore and retirement

Nightly local backups contain one custom-format dump per tenant and are kept for 14 days by
default. An operator can run `make backup`, list copies with `make backups`, and restore only this
database with `make restore DB=billing AT=latest`. Stop the service first. Restore validates the
dump, terminates connections to billing, and restores in one transaction. Other tenants stay
untouched. There is no PITR. Copies are local to the server unless the optional
[offsite copies](offsite-backup.md) are set up.

To retire a tenant, remove its descriptor first. That stops management but does not erase data.
After confirming retirement, an operator manually drops the database and its two roles, then
removes its password keys from the Ansible-managed tenant secret file. Old backups remain until retention
expires. Removing the descriptor or keys alone is never a deletion operation.
