.PHONY: up down build logs status psql backup backups restore apply-roles rotate-secrets new-role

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

backups:
	docker exec postgres-backup ls -lh /backups

# Usage: make restore FILE=/backups/uye-20260709T030000Z.sql.gz
restore:
	@test -n "$(FILE)" || { echo "Usage: make restore FILE=/backups/<name>.sql.gz  (see: make backups)"; exit 1; }
	./scripts/restore.sh "$(FILE)"

# Sync postgres/roles/*.sql into the cluster. The deployer does this every poll cycle on the
# server; this target is the manual equivalent for local work and for a same-minute rollout.
apply-roles:
	POSTGRES_COMPOSE_DIR=$(CURDIR) ./scripts/apply-roles.sh

# Usage: VAULT_TOKEN=<admin-token> make new-role APP=myapp
new-role:
	@test -n "$(APP)" || { echo "Usage: VAULT_TOKEN=<admin-token> make new-role APP=<app-name>"; exit 1; }
	./scripts/new-app-role.sh "$(APP)"

# Re-read the superuser password from Vault into the secrets volume. Only affects a FRESH volume:
# on an existing cluster the password already lives in the database, so an actual rotation is
# `vault kv put secret/postgres/superuser ...` followed by ALTER ROLE, then this to resync the file.
rotate-secrets:
	FORCE_REFRESH=1 $(COMPOSE) run --rm postgres-init
	@echo ""
	@echo "Secrets volume refreshed. If the cluster already exists, also rotate the live password:"
	@echo "  make psql   then:   ALTER ROLE $(POSTGRES_USER) WITH PASSWORD '<the new value>';"
