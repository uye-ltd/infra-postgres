.PHONY: up up-pooler down build logs status psql tenants backup backups restore apply-tenants rotate-superuser new-tenant seed-tenant

COMPOSE = docker compose -f docker/docker-compose.yml
POSTGRES_USER ?= postgres

up:
	$(COMPOSE) up -d

up-pooler:
	@auth="$$(./scripts/pgbouncer-auth.sh && printf _)" && \
	  PGBOUNCER_AUTH="$${auth%_}" $(COMPOSE) up -d --wait --force-recreate --no-deps pgbouncer


down:
	$(COMPOSE) --profile pooling down

# Local first-run only. On the server the signed GHCR images are pulled instead — a local build
# would be unsigned yet carry the same tag, defeating the executor's signature check.
build:
	$(COMPOSE) --profile pooling build --pull

logs:
	$(COMPOSE) logs -f postgres

status:
	$(COMPOSE) ps

psql:
	$(COMPOSE) exec postgres psql -U $(POSTGRES_USER) -d postgres

# Take a dump right now, outside the cron schedule.
backup:
	$(COMPOSE) exec -T postgres-backup /backup.sh

# One backup run per directory: /backups/<timestamp>/{globals.sql.gz,<db>.dump}
backups:
	$(COMPOSE) exec -T postgres-backup ls -lhR /backups

# Restore ONE tenant database; every other database is left alone.
# Usage: make restore DB=billing [AT=20260709T030000Z]   (AT defaults to the latest run)
AT ?= latest
restore:
	@test -n "$(DB)" || { echo "Usage: make restore DB=<db> [AT=<timestamp>]  (see: make backups)"; exit 1; }
	./scripts/restore.sh "$(DB)" "$(AT)"

# Tenant databases with owner, connection limit, live connections and size.
tenants:
	@$(COMPOSE) exec -T postgres psql -X -U $(POSTGRES_USER) -d postgres -c \
	  "SELECT d.datname AS db, pg_get_userbyid(d.datdba) AS owner, d.datconnlimit AS conn_limit, \
	          (SELECT count(*) FROM pg_stat_activity a WHERE a.datname = d.datname) AS conns, \
	          pg_size_pretty(pg_database_size(d.datname)) AS size \
	     FROM pg_database d WHERE NOT d.datistemplate AND d.datname <> 'postgres' ORDER BY 1"

# Provision postgres/tenants/*.conf into the cluster. The Ansible executor does this every cycle on
# the server; this target is the manual equivalent for local work.
apply-tenants:
	POSTGRES_COMPOSE_DIR=$(CURDIR) ./scripts/apply-tenants.sh

# Create a non-secret descriptor; production passwords are seeded by Ansible after it is merged.
new-tenant:
	@test -n "$(APP)" || { echo "Usage: make new-tenant APP=<app-name> [EXTENSIONS=\"vector\"]"; exit 1; }
	./scripts/new-tenant.sh "$(APP)" $(EXTENSIONS)

seed-tenant:
	@test -n "$(APP)" || { echo "Usage: make seed-tenant APP=<app-name>"; exit 1; }
	./scripts/seed-tenant.sh "$(APP)"

rotate-superuser:
	./scripts/rotate-superuser.sh
