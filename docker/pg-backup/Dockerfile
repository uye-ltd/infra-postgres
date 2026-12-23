# Scheduled pg_dumpall sidecar.
#
# Based on the same Postgres major as the server: pg_dumpall refuses to dump a server newer than
# itself, so these two versions must be bumped together. The alpine variant brings busybox crond
# along for free. Only age and rclone, for the optional offsite copy, come from elsewhere.
#
# Fully-qualified FROM: the base image never depends on short-name resolution.
# Dependabot moves the digest (tag kept for readability; major bumps are manual).
FROM docker.io/rclone/rclone:1.76.1@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134 AS rclone

# Bumped by hand: age has no image. The checksums are listed on its GitHub release page.
FROM scratch AS age-amd64
ADD --checksum=sha256:63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd \
    https://github.com/FiloSottile/age/releases/download/v1.4.0/age-v1.4.0-linux-amd64.tar.gz /age.tar.gz
FROM scratch AS age-arm64
ADD --checksum=sha256:2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436 \
    https://github.com/FiloSottile/age/releases/download/v1.4.0/age-v1.4.0-linux-arm64.tar.gz /age.tar.gz
FROM age-${TARGETARCH} AS age

FROM docker.io/postgres:18-alpine@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5

LABEL org.opencontainers.image.source="https://github.com/uye-ltd/infra-postgres" \
      org.opencontainers.image.title="uye-pg-backup" \
      org.opencontainers.image.description="Cron-scheduled per-database pg_dump backups with retention pruning and single-database restore"

COPY --from=rclone /usr/local/bin/rclone /usr/local/bin/rclone
RUN --mount=from=age,target=/download \
    tar -xzof /download/age.tar.gz -C /usr/local/bin --strip-components=1 age/age

COPY entrypoint.sh /entrypoint.sh
COPY backup.sh /backup.sh
COPY offsite.sh /offsite.sh
COPY restore.sh /restore.sh
RUN chmod +x /entrypoint.sh /backup.sh /offsite.sh /restore.sh
RUN busybox --list | grep -qx flock

VOLUME ["/backups"]

# Runs as root: crond needs it, and root can read the 0400 root-owned secret file.
ENTRYPOINT ["/entrypoint.sh"]
