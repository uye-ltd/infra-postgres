FROM docker.io/postgres:18-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5 AS build
RUN apk add --no-cache build-base curl libevent-dev openssl-dev pkgconf
WORKDIR /build
RUN (curl -fsSLo pgbouncer.tar.gz --retry 1 --retry-all-errors --connect-timeout 10 --max-time 30 \
      https://www.pgbouncer.org/downloads/files/1.26.2/pgbouncer-1.26.2.tar.gz \
 || curl -fsSLo pgbouncer.tar.gz --retry 1 --retry-all-errors --connect-timeout 10 --max-time 30 \
      https://apt.postgresql.org/pub/repos/apt/pool/main/p/pgbouncer/pgbouncer_1.26.2.orig.tar.gz) \
 && echo 'bc3c7241160cda1648d34a89bea317b2a0be5db0a276b4232b4a880d603956d7  pgbouncer.tar.gz' | sha256sum -c - \
 && tar -xzf pgbouncer.tar.gz --strip-components=1 \
 && ./configure --prefix=/usr/local --without-cares \
 && make pgbouncer

FROM docker.io/postgres:18-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5
LABEL org.opencontainers.image.source="https://github.com/uye-ltd/infra-postgres"
RUN apk add --no-cache libevent
COPY --from=build /build/pgbouncer /usr/local/bin/pgbouncer
COPY pgbouncer.ini /etc/pgbouncer.ini
COPY --chmod=755 check-tenants.sh /usr/local/bin/check-tenants
USER 999:999
HEALTHCHECK --interval=10s --timeout=5s --retries=5 CMD ["psql", "-XwqAt", "-h", "/tmp", "-p", "6432", "-U", "pgbouncer", "-d", "pgbouncer", "-c", "SHOW VERSION"]
ENTRYPOINT ["pgbouncer", "/etc/pgbouncer.ini"]
