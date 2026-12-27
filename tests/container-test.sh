#!/usr/bin/env bash

set -euo pipefail

IMAGE="${1:-localhost/netbird-vpn-exit:dev}"
DOCKER="${DOCKER:-docker}"
P="nbxct$$"
WORK="$(mktemp -d)"

cleanup() {
  if [[ -n "${NB_SETUP_KEY:-}" ]]; then
    "$DOCKER" exec "$P-gw" netbird deregister >/dev/null 2>&1 || true
  fi
  "$DOCKER" rm -f "$P-gw" "$P-provider" >/dev/null 2>&1 || true
  "$DOCKER" network rm "$P" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*"
  gw_logs | grep -E "vpn-exit|Error" | head -20
  exit 1
}

gw_logs() { "$DOCKER" logs "$P-gw" 2>&1 || true; }
logged() { [[ "$(gw_logs)" =~ $1 ]]; }

wg_tool() { "$DOCKER" run --rm -i --entrypoint wg "$IMAGE" "$@"; }

umask 077
wg_tool genkey >"$WORK/gw.key"
wg_tool genkey >"$WORK/provider.key"
gw_pub="$(wg_tool pubkey <"$WORK/gw.key")"
provider_pub="$(wg_tool pubkey <"$WORK/provider.key")"
chmod 644 "$WORK"/*.key
chmod 755 "$WORK"

"$DOCKER" network create --subnet 10.231.0.0/24 "$P" >/dev/null
"$DOCKER" run -d --name "$P-provider" --network "$P" --ip 10.231.0.10 \
  --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 -v "$WORK:/w:ro" \
  --entrypoint sh "$IMAGE" -c "
    ip link add wg0 type wireguard 2>/dev/null || WG_PROCESS_FOREGROUND=0 wireguard-go wg0
    wg set wg0 listen-port 51820 private-key /w/provider.key peer $gw_pub allowed-ips 10.2.0.2/32
    ip addr add 10.2.0.1/24 dev wg0 && ip link set wg0 up
    nft add table ip nat
    nft add chain ip nat post '{ type nat hook postrouting priority srcnat; }'
    nft add rule ip nat post oifname eth0 masquerade
    exec sleep infinity" >/dev/null

cat >"$WORK/wg.conf" <<EOF
[Interface]
PrivateKey = $(cat "$WORK/gw.key")
Address = 10.2.0.2/32
DNS = 10.2.0.1

[Peer]
PublicKey = $provider_pub
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 10.231.0.10:51820
EOF
chmod 644 "$WORK/wg.conf"

out="$("$DOCKER" run --rm -e NB_USE_NETSTACK_MODE=true -e NB_SETUP_KEY=x "$IMAGE" 2>&1 || true)"
[[ "$out" == *"NB_USE_NETSTACK_MODE is not supported"* ]] || fail "netstack mode was not refused: $out"
echo "PASS: netstack mode is refused"

out="$("$DOCKER" run --rm "$IMAGE" 2>&1 || true)"
[[ "$out" == *"set NB_SETUP_KEY"* ]] || fail "a first start without a setup key was not refused: $out"
echo "PASS: a first start without a setup key is refused"

with_netbird=false
[[ -n "${NB_SETUP_KEY:-}" ]] && with_netbird=true

"$DOCKER" run -d --name "$P-gw" --network "$P" \
  --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SYS_ADMIN --cap-add SYS_RESOURCE --device /dev/net/tun \
  --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.rp_filter=2 \
  --sysctl net.ipv4.conf.default.rp_filter=2 --sysctl net.ipv6.conf.all.disable_ipv6=0 \
  --sysctl net.ipv6.conf.all.forwarding=1 \
  -v "$WORK/wg.conf:/config/wg.conf:ro" \
  -e NB_SETUP_KEY="${NB_SETUP_KEY:-00000000-0000-0000-0000-000000000000}" \
  -e NB_MANAGEMENT_URL="${NB_MANAGEMENT_URL:-https://127.0.0.1:9}" \
  -e NB_HOSTNAME="vpn-exit-ci-$P" \
  -e NB_DISABLE_USERSPACE_ROUTING=false \
  "$IMAGE" >/dev/null

for ((i = 0; i < 30; i++)); do
  logged "the kill switch is on" && break
  [[ -n "$("$DOCKER" ps -q --filter "name=$P-gw")" ]] || fail "the container exited."
  sleep 1
done
logged "the kill switch is on" || fail "the provider tunnel did not come up."
echo "PASS: provider tunnel and kill switch up"

# The NetBird daemon must run with userspace routing off, whatever the env says.
daemon_env=""
for ((i = 0; i < 20; i++)); do
  # shellcheck disable=SC2016 # expanded by the container's shell
  daemon_env="$("$DOCKER" exec "$P-gw" sh -c 'pid=$(pgrep -f "netbird service run" | head -1) && tr "\0" "\n" </proc/$pid/environ' 2>/dev/null || true)"
  [[ -n "$daemon_env" ]] && break
  sleep 0.5
done
[[ "$daemon_env" == *"NB_DISABLE_USERSPACE_ROUTING=true"* && "$daemon_env" != *"NB_DISABLE_USERSPACE_ROUTING=false"* ]] ||
  fail "NetBird runs without NB_DISABLE_USERSPACE_ROUTING=true."
echo "PASS: NetBird runs with userspace routing off, even when the env turns it on"

for ((i = 0; i < 30; i++)); do
  logged "exit IP through the provider:|could not reach" && break
  sleep 1
done
for ((i = 0; i < 5; i++)); do
  out="$("$DOCKER" exec -e VPN_EXIT_SKIP_NETBIRD_CHECK=true "$P-gw" vpn-exit health 2>&1)" && break
  sleep 3
done
[[ -z "$out" ]] || fail "the internet was not reachable through the provider tunnel: $out"
echo "PASS: internet reachable through the provider tunnel"
# The lookup services are outside our control (and rate limit shared IPs), so a miss
# is reported, not failed.
if logged "exit IP through the provider:"; then echo "PASS: exit IP logged"; else
  echo "NOTE: no exit IP logged; the lookup service may be rate limiting this IP."
fi
if logged "exit location: "; then echo "PASS: exit location logged for the route name"; else
  echo "NOTE: no exit location logged; add falls back to asking for a route name."
fi

if ! $with_netbird; then
  out="$("$DOCKER" exec "$P-gw" vpn-exit health 2>&1 || true)"
  [[ "$out" == *"NetBird is not connected"* ]] || fail "health should fail only on NetBird, got: $out"
  echo "PASS: health check fails only on NetBird (no setup key given)"
  exit 0
fi

for ((i = 0; i < 40; i++)); do
  "$DOCKER" exec "$P-gw" vpn-exit health >/dev/null 2>&1 && break
  sleep 3
done
"$DOCKER" exec "$P-gw" vpn-exit health || fail "the container did not become healthy."
"$DOCKER" exec "$P-gw" netbird status | grep -E "Management|Signal"
echo "PASS: NetBird connected and the exit node is healthy"
