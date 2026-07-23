# Wrapper around the upstream pgvector image (which is itself postgres:18 + the vector extension).
#
# Why wrap it at all: the infra-runner deployer only pulls images carrying a cosign signature
# whose OIDC identity matches THIS repo's CI workflow. Upstream images are not signed that way,
# so we rebuild here, push to GHCR, and cosign-sign in ci.yml.
#
# The wrapper also bakes in postgresql.conf. That is deliberate: the deployer-managed `postgres`
# service cannot use host bind mounts (see docker/docker-compose.yml), so a tuning change has to
# travel as an image layer. Edit postgresql.conf, push, and the deployer rolls it out.
#
# The registry is spelled out: CI builds with Buildah, which refuses to resolve short names that
# aren't in the containers-common shortname alias table (Docker would silently assume docker.io).
FROM docker.io/pgvector/pgvector:pg18

LABEL org.opencontainers.image.source="https://github.com/uye-ltd/infra-postgres" \
      org.opencontainers.image.title="uye-postgres" \
      org.opencontainers.image.description="Postgres 18 + pgvector for UYE infra, deployed via infra-runner"

COPY postgresql.conf /etc/postgresql/postgresql.conf

# --data-checksums cannot be turned on after initdb without a full dump/restore, so it has to be
# set here, on the very first boot of a fresh volume.
ENV POSTGRES_INITDB_ARGS="--data-checksums"
