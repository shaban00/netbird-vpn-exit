# NetBird client that serves as an exit node through a VPN provider's WireGuard server.
ARG NETBIRD_IMAGE=netbirdio/netbird:0.86.0@sha256:7f81a50e7c72d5c5503316cf1515052519defda2a291794f52d3bc2b0bac32d7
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
