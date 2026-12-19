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

Join the shared `postgres-net` network and connect to `postgres:5432/billing`. The host port is
bound to `127.0.0.1` only. The owner runs migrations; the app role runs normal queries. The app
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

## Privileges and extensions

`billing_owner` owns the database and `public` schema. It can create, alter and drop objects in
its database and set per-database options. `billing_app` has `CONNECT`, schema usage, and default
table, sequence and function privileges for objects **created by the owner**. A table created by
another role will not inherit those grants.

If migrations create another schema, grant `USAGE` on it to the app role; default table
privileges do not grant schema usage. To hide one owner-created table, revoke its app grants in
a migration. The tenant job does not restore grants on existing tables.

Request an extension or a new connection limit by editing the tenant `.conf`. Extensions are
created only if missing; removing an extension from the file does not drop it. The cluster's
`max_connections` is 100, so keep service pool sizes below their database limit.

## Backup, restore and retirement

Nightly local backups contain one custom-format dump per tenant and are kept for 14 days by
default. An operator can run `make backup`, list copies with `make backups`, and restore only this
database with `make restore DB=billing AT=latest`. Stop the service first. Restore validates the
dump, terminates connections to billing, and restores in one transaction. Other tenants stay
untouched. Copies are local to the server; there is no off-site copy or PITR.

To retire a tenant, remove its descriptor first. That stops management but does not erase data.
After confirming retirement, an operator manually drops the database and its two roles, then
removes its password keys from the Ansible-managed tenant secret file. Old backups remain until retention
expires. Removing the descriptor or keys alone is never a deletion operation.
