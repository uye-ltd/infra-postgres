# Wrapper around the upstream pgvector image (which is itself postgres:18 + the vector extension).
#
# Why wrap it at all: the Ansible executor only pulls images carrying a cosign signature
# whose OIDC identity matches THIS repo's CI workflow. Upstream images are not signed that way,
# so we rebuild here, push to GHCR, and cosign-sign in ci.yml.
#
# The wrapper also bakes in postgresql.conf. That is deliberate: the executor-managed `postgres`
# service cannot use host bind mounts (see docker/docker-compose.yml), so a tuning change has to
# travel as an image layer. Edit postgresql.conf, push, and the executor rolls it out.
#
# The registry is spelled out so the base image never depends on a client's short-name resolution.
# Dependabot moves the digest (tag kept for readability; major bumps are manual).
FROM docker.io/pgvector/pgvector:pg18@sha256:63e9cea029fb69c2afb405eadc3e39e40d0619028d7745d203c04fd3352d3f2d

LABEL org.opencontainers.image.source="https://github.com/uye-ltd/infra-postgres" \
      org.opencontainers.image.title="uye-postgres" \
      org.opencontainers.image.description="Postgres 18 + pgvector for UYE infra, deployed via the Ansible executor"

COPY postgresql.conf /etc/postgresql/postgresql.conf

# --data-checksums cannot be turned on after initdb without a full dump/restore, so it has to be
# set here, on the very first boot of a fresh volume.
ENV POSTGRES_INITDB_ARGS="--data-checksums"
