-- Template for a per-application role + database.
--
-- Copy to postgres/roles/<app-name>.sql and replace app_example throughout, or let
-- scripts/new-app-role.sh do it. Applied by scripts/apply-roles.sh, which the deployer runs on
-- EVERY poll cycle — so everything here must be idempotent and safe to re-run indefinitely.
--
-- The password arrives through the APP_PASSWORD environment variable rather than a -v flag, so
-- it never appears in the host's process list.
\set ON_ERROR_STOP on
\getenv app_password APP_PASSWORD

\if :{?app_password}
\else
  \warn 'APP_PASSWORD must be set'
  \quit 1
\endif

-- CREATE ROLE / CREATE DATABASE have no IF NOT EXISTS, and CREATE DATABASE cannot run inside a
-- transaction or a DO block. \gexec is the way out: the SELECT yields the DDL text only when the
-- object is absent, and \gexec executes each returned row as its own statement.
SELECT 'CREATE ROLE app_example LOGIN'
 WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_example')\gexec

-- Unconditional, so rotating the secret in Vault propagates on the next cycle.
ALTER ROLE app_example WITH LOGIN PASSWORD :'app_password';

SELECT 'CREATE DATABASE app_example OWNER app_example'
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'app_example')\gexec

-- Keep every other role out of this database.
REVOKE ALL ON DATABASE app_example FROM PUBLIC;
GRANT CONNECT ON DATABASE app_example TO app_example;

-- Extensions are per-database, so this has to happen after connecting to the new one.
-- \connect reuses PGPASSWORD from the environment.
\connect app_example

CREATE EXTENSION IF NOT EXISTS vector;

-- PUBLIC can create objects in the public schema on PG < 15; harmless and idempotent to revoke.
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT ALL ON SCHEMA public TO app_example;
