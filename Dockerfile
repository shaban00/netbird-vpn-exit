# NetBird client that serves as an exit node through a VPN provider's WireGuard server.
ARG NETBIRD_IMAGE=netbirdio/netbird:0.86.1@sha256:6cf2ab75e3359c54a4cb8afbbd97f06483e71baef842cb41ea989609cb8efadf
FROM ${NETBIRD_IMAGE}

# The base image can lag behind Alpine security fixes.
RUN apk upgrade --no-cache && \
    apk add --no-cache curl nftables wireguard-tools-wg wireguard-go

COPY rootfs/ /

ENV VPN_CONFIG=/config/wg.conf \
    NB_INTERFACE_NAME=wt0 \
    NB_DISABLE_USERSPACE_ROUTING=true

HEALTHCHECK --interval=30s --timeout=20s --start-period=90s --retries=3 \
    CMD ["vpn-exit", "health"]

ENTRYPOINT ["/usr/local/bin/vpn-exit-entrypoint.sh"]
