-- Provision one tenant: a database plus its two roles. The single template for every tenant.
--
-- Applied by the Ansible-managed unprivileged tenant job on every executor cycle, once per
-- postgres/tenants/<app>.conf — so everything here must be idempotent and safe to re-run forever.
-- CI applies it twice to prove that.
--
-- This file owns the tenant's *boundary* only: existence, credentials, isolation, extensions and
-- default privileges. Everything inside the database — schema, migrations, per-database settings —
-- belongs to the service's own repo (see docs/tenant-contract.md).
--
--   <db>_owner  owns the database and the public schema. Migrations run as this role.
--   <db>_app    runtime role. Can read and write rows in tables the owner creates; cannot create,
--               alter or drop anything.
--
-- psql variables (non-secret, passed with -v by scripts/lib/tenants.sh):
--   db                snake_case database name
--   extensions        space-separated extension names, possibly empty
--   connection_limit  integer, -1 for unlimited
-- Passwords arrive through the OWNER_PASSWORD / APP_PASSWORD environment variables, read with
-- \getenv, never with -v: argv is visible in the host's process list.
\set ON_ERROR_STOP on
\getenv owner_password OWNER_PASSWORD
\getenv app_password APP_PASSWORD

\if :{?db}
\else
  \warn 'psql variable db must be set'
  \quit 1
\endif
\if :{?owner_password}
\else
  \warn 'OWNER_PASSWORD must be set'
  \quit 1
\endif
\if :{?app_password}
\else
  \warn 'APP_PASSWORD must be set'
  \quit 1
\endif

\set owner :db _owner
\set app :db _app

-- CREATE ROLE / CREATE DATABASE have no IF NOT EXISTS, and CREATE DATABASE cannot run inside a
-- transaction or a DO block. \gexec is the way out: the SELECT yields the DDL text only when the
-- object is absent, and \gexec executes each returned row as its own statement.
SELECT format('CREATE ROLE %I LOGIN', :'owner')
 WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'owner')\gexec
SELECT format('CREATE ROLE %I LOGIN', :'app')
 WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'app')\gexec

-- Keep the passwords out of the server log: a failing statement is logged with its text, and so
-- is a slow one (log_min_duration_statement), cleartext password included. Session-local; needs
-- the superuser this job connects as.
SET log_min_duration_statement = -1;
SET log_min_error_statement = panic;
SET log_statement = 'none';

-- Unconditional, so rotating a password in the Ansible-managed secret file propagates on the next cycle. The attribute list
-- also pins the roles down should anyone have widened them by hand.
ALTER ROLE :"owner" WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
  PASSWORD :'owner_password';
ALTER ROLE :"app" WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
  PASSWORD :'app_password';

SELECT format('CREATE DATABASE %I OWNER %I', :'db', :'owner')
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'db')\gexec

ALTER DATABASE :"db" OWNER TO :"owner";
-- Per-database, so one runaway tenant cannot eat the whole max_connections budget. Superuser
-- connections (backups, the tenant job) are exempt.
ALTER DATABASE :"db" CONNECTION LIMIT :connection_limit;

-- Keep every other tenant out. The owner keeps its rights by virtue of owning the database.
REVOKE ALL ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE :"db" TO :"app";
-- The stock maintenance databases grant CONNECT to PUBLIC too; close that for tenants. Superusers
-- are unaffected. Re-revoking is a no-op.
REVOKE CONNECT ON DATABASE postgres FROM PUBLIC;
REVOKE CONNECT ON DATABASE template1 FROM PUBLIC;

-- Everything below is per-database, so it has to happen inside the tenant's database.
-- \connect reuses PGPASSWORD from the environment.
\connect :db

-- Installing an extension usually needs superuser, which is why extensions are declared in the
-- tenant's .conf here rather than created by the service's own migrations.
-- Only missing ones are emitted, which keeps a NOTICE out of the provision log every cycle.
-- Removing a name from EXTENSIONS does not drop the extension: the service's data may depend on it.
SELECT format('CREATE EXTENSION IF NOT EXISTS %I', e)
  FROM unnest(string_to_array(:'extensions', ' ')) AS e
 WHERE e <> '' AND NOT EXISTS (SELECT FROM pg_extension WHERE extname = e)\gexec

-- On PG15+ public is owned by pg_database_owner, so <db>_owner already has full rights on it.
-- The runtime role may look things up in it but not create anything.
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO :"app";

-- Whatever the owner creates — i.e. whatever migrations create — is usable by the runtime role
-- automatically. Deliberately no GRANT ... ON ALL TABLES here: re-granting every cycle would undo
-- a migration that revokes access to a particular table on purpose.
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner"
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"app";
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner"
  GRANT USAGE, SELECT ON SEQUENCES TO :"app";
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner"
  GRANT EXECUTE ON FUNCTIONS TO :"app";
