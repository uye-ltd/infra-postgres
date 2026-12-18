# Scheduled pg_dumpall sidecar.
#
# Based on the same Postgres major as the server: pg_dumpall refuses to dump a server newer than
# itself, so these two versions must be bumped together. The alpine variant brings busybox crond
# along for free, which keeps the image free of any download step.
#
# Fully-qualified FROM: the base image never depends on short-name resolution.
# Dependabot moves the digest (tag kept for readability; major bumps are manual).
FROM docker.io/postgres:18-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5

LABEL org.opencontainers.image.source="https://github.com/uye-ltd/infra-postgres" \
      org.opencontainers.image.title="uye-pg-backup" \
      org.opencontainers.image.description="Cron-scheduled per-database pg_dump backups with retention pruning and single-database restore"

COPY entrypoint.sh /entrypoint.sh
COPY backup.sh /backup.sh
COPY restore.sh /restore.sh
RUN chmod +x /entrypoint.sh /backup.sh /restore.sh
RUN busybox --list | grep -qx flock

VOLUME ["/backups"]

# Runs as root: crond needs it, and root can read the 0400 root-owned secret file.
ENTRYPOINT ["/entrypoint.sh"]
