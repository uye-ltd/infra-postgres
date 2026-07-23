# Scheduled pg_dumpall sidecar.
#
# Based on the same Postgres major as the server: pg_dumpall refuses to dump a server newer than
# itself, so these two versions must be bumped together. The alpine variant brings busybox crond
# along for free, which keeps the image free of any download step — worth caring about, since the
# self-hosted runner's egress is restricted to DNS and HTTPS.
#
# Fully-qualified FROM: Buildah will not resolve short names.
FROM docker.io/postgres:18-alpine

LABEL org.opencontainers.image.source="https://github.com/uye-ltd/infra-postgres" \
      org.opencontainers.image.title="uye-pg-backup" \
      org.opencontainers.image.description="Cron-scheduled pg_dumpall backups with retention pruning"

COPY entrypoint.sh /entrypoint.sh
COPY backup.sh /backup.sh
RUN chmod +x /entrypoint.sh /backup.sh

VOLUME ["/backups"]

# Runs as root: crond needs it, and root can read the 0400 root-owned secret file.
ENTRYPOINT ["/entrypoint.sh"]
