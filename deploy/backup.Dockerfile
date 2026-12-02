# Backup/restore tooling image for ARTEX. Built on the host (or by the images
# workflow) and pinned by digest in deploy/pins.env as BACKUP_IMAGE.
#
# Why a custom image: the backup needs pg_dump matching the Postgres major
# version, age and rclone, and the restore needs a psql client and docker CLI.
# Installing those at run time would make a backup depend on the network.
FROM alpine:3.22

ARG DOCKER_CLI_VERSION=28.5.1

RUN set -eux; \
    apk add --no-cache \
      bash postgresql16-client age rclone tar gzip coreutils findutils \
      ca-certificates curl; \
    # docker CLI only (no daemon): the restore talks to the host's socket.
    case "$(uname -m)" in \
      x86_64) arch=x86_64 ;; aarch64) arch=aarch64 ;; *) echo "unsupported arch $(uname -m)" >&2; exit 1 ;; esac; \
    curl -fsSL "https://download.docker.com/linux/static/stable/${arch}/docker-${DOCKER_CLI_VERSION}.tgz" \
      | tar -xz --strip-components=1 -C /usr/local/bin docker/docker; \
    apk add --no-cache docker-cli-compose; \
    rm -rf /var/cache/apk/*

COPY scripts/backup.sh scripts/restore.sh /scripts/
RUN chmod 0755 /scripts/backup.sh /scripts/restore.sh

ENTRYPOINT ["/bin/bash"]
CMD ["/scripts/backup.sh"]
