# Caddy image for ARTEX: DuckDNS DNS-01 (ACME without inbound port) and the
# docker-proxy reverse-proxy plugin (so the upstream stays res-ip:8787 and
# container IP changes after a redeploy cannot break TLS).
#
# Every base and plugin version is pinned; pins.env holds the digests.
ARG CADDY_VERSION=2.10-alpine
ARG CADDY_BUILDER_VERSION=2.10-builder-alpine
ARG CADDY_DOCKERD_VERSION=v2.10.2

FROM caddy:${CADDY_BUILDER_VERSION} AS builder
RUN xcaddy build \
      --with github.com/caddy-dns/duckdns@v0.5.0 \
      --with github.com/lucaslorentz/caddy-docker-proxy/v2@${CADDY_DOCKERD_VERSION}

FROM caddy:${CADDY_VERSION}
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
# The Caddyfile is mounted from ./caddy/Caddyfile at run time (compose.prod.yml),
# not baked, so a hostname or token change does not need an image rebuild.
ENTRYPOINT ["caddy"]
CMD ["run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
