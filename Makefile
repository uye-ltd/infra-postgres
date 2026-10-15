.PHONY: up down build logs status psql tenants backup backups restore apply-tenants rotate-secrets new-tenant

COMPOSE = docker compose -f docker/docker-compose.yml
POSTGRES_USER ?= postgres

up:
	$(COMPOSE) up -d

down:
	$(COMPOSE) down

# Local first-run only. On the server the signed GHCR images are pulled instead — a local build
# would be unsigned yet carry the same tag, defeating the deployer's signature check.
build:
	$(COMPOSE) build --pull

logs:
	$(COMPOSE) logs -f postgres

status:
	$(COMPOSE) ps

psql:
	docker exec -it postgres psql -U $(POSTGRES_USER) -d postgres

# Take a dump right now, outside the cron schedule.
backup:
	docker exec postgres-backup /backup.sh

# One backup run per directory: /backups/<timestamp>/{globals.sql.gz,<db>.dump}
backups:
	docker exec postgres-backup ls -lhR /backups

# Restore ONE tenant database; every other database is left alone.
# Usage: make restore DB=billing [AT=20260709T030000Z]   (AT defaults to the latest run)
AT ?= latest
restore:
	@test -n "$(DB)" || { echo "Usage: make restore DB=<db> [AT=<timestamp>]  (see: make backups)"; exit 1; }
	./scripts/restore.sh "$(DB)" "$(AT)"

# Tenant databases with owner, connection limit, live connections and size.
tenants:
	@docker exec postgres psql -X -U $(POSTGRES_USER) -d postgres -c \
	  "SELECT d.datname AS db, pg_get_userbyid(d.datdba) AS owner, d.datconnlimit AS conn_limit, \
	          (SELECT count(*) FROM pg_stat_activity a WHERE a.datname = d.datname) AS conns, \
	          pg_size_pretty(pg_database_size(d.datname)) AS size \
	     FROM pg_database d WHERE NOT d.datistemplate AND d.datname <> 'postgres' ORDER BY 1"

# Provision postgres/tenants/*.conf into the cluster. The deployer does this every poll cycle on
# the server; this target is the manual equivalent for local work and for a same-minute rollout.
apply-tenants:
	POSTGRES_COMPOSE_DIR=$(CURDIR) ./scripts/apply-tenants.sh

# Usage: VAULT_TOKEN=<admin-token> make new-tenant APP=billing [EXTENSIONS="vector pg_trgm"]
new-tenant:
	@test -n "$(APP)" || { echo "Usage: VAULT_TOKEN=<admin-token> make new-tenant APP=<app-name> [EXTENSIONS=\"vector\"]"; exit 1; }
	./scripts/new-tenant.sh "$(APP)" $(EXTENSIONS)

# Re-read the superuser password from Vault into the secrets volume. Only affects a FRESH volume:
# on an existing cluster the password already lives in the database, so an actual rotation is
# `vault kv put secret/postgres/superuser ...` followed by ALTER ROLE, then this to resync the file.
rotate-secrets:
	FORCE_REFRESH=1 $(COMPOSE) run --rm postgres-init
	@echo ""
	@echo "Secrets volume refreshed. If the cluster already exists, also rotate the live password:"
	@echo "  make psql   then:   ALTER ROLE $(POSTGRES_USER) WITH PASSWORD '<the new value>';"
