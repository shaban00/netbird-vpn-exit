#!/usr/bin/env bash
set -euo pipefail

if [[ -z "${NB_SETUP_KEY:-}" && -z "${NB_SETUP_KEY_FILE:-}" ]] &&
  ! ls /var/lib/netbird/*.json >/dev/null 2>&1; then
  echo "vpn-exit: set NB_SETUP_KEY (a setup key from the NetBird dashboard) for the first start." >&2
  exit 1
fi

# NetBird must route exit traffic through the kernel, where the kill switch is.
# Without this, its userspace forwarder would send it out the normal route.
export NB_DISABLE_USERSPACE_ROUTING=true
case "${NB_USE_NETSTACK_MODE:-}" in
1 | t | T | true | TRUE | True)
  echo "vpn-exit: NB_USE_NETSTACK_MODE is not supported: exit traffic would bypass the kill switch." >&2
  exit 1
  ;;
esac

vpn-exit up
vpn-exit watch &

exec /usr/local/bin/netbird-entrypoint.sh "$@"
