# One-shot secret fetcher: AppRole-authenticates to Vault and drops the Postgres superuser
# password into the shared `postgres-secrets` volume, where the `postgres` service picks it up
# via POSTGRES_PASSWORD_FILE.
#
# This is built as an image rather than bind-mounting entrypoint.sh so that docker-compose.yml
# contains ZERO host bind mounts. The deployer parses the entire compose file even when it acts
# on a single service, and relative bind paths would resolve inside the deployer container.
#
# Fully-qualified FROM: Buildah will not resolve short names.
FROM docker.io/hashicorp/vault:1.19

LABEL org.opencontainers.image.source="https://github.com/uye-ltd/infra-postgres" \
      org.opencontainers.image.title="uye-postgres-init" \
      org.opencontainers.image.description="Fetches the Postgres superuser password from Vault via AppRole"

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
