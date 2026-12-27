#!/usr/bin/env bash

# shellcheck disable=SC2015

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VPN_EXIT="${VPN_EXIT:-$ROOT/rootfs/usr/local/bin/vpn-exit}"
P="nbx$$"
WORK="$(mktemp -d)"
FAILED=0

# nsenter only switches the network namespace; ip netns exec also remounts
# /sys, which fails in an unprivileged container.
ns() { nsenter --net="/run/netns/$P-$1" -- "${@:2}"; }

cleanup() {
  local n
  stop_watch
  pkill -f "nc -l -k -p 800" 2>/dev/null || true
  for n in client gw isp provider web; do ip netns del "$P-$n" 2>/dev/null || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT

# stop_watch: the background job is a subshell; the watch loop itself runs
# under nsenter, so killing the job's PID alone leaves it running.
stop_watch() {
  pkill -f "$VPN_EXIT watch" 2>/dev/null || true
  [[ -n "${WATCH_PID:-}" ]] && kill "$WATCH_PID" 2>/dev/null || true
  WATCH_PID=""
  local i
  for ((i = 0; i < 20; i++)); do
    pgrep -f "$VPN_EXIT watch" >/dev/null || return 0
    sleep 0.1
  done
}

pass() { echo "PASS: $*"; }
fail() {
  echo "FAIL: $*"
  FAILED=1
}

link() { # link NS1 IF1 NS2 IF2
  ip link add "$P-a" type veth peer name "$P-b"
  ip link set "$P-a" netns "$P-$1"
  ip link set "$P-b" netns "$P-$3"
  ns "$1" ip link set "$P-a" name "$2" up
  ns "$3" ip link set "$P-b" name "$4" up
}

web_count() {
  ns web nft -j list counter inet count "$1" | sed -n 's/.*"packets": *\([0-9]*\).*/\1/p'
}

reset_counts() { ns web nft reset counters >/dev/null; }

reaches() { # reaches NS DEST
  if [[ "$2" == *:* ]]; then
    ns "$1" ping -6 -c 2 -W 1 -i 0.3 "$2" >/dev/null 2>&1
  else
    ns "$1" ping -c 2 -W 1 -i 0.3 "$2" >/dev/null 2>&1
  fi
}

setup() {
  local n
  for n in client gw isp provider web; do
    ip netns add "$P-$n"
    ns "$n" ip link set lo up
    ns "$n" sysctl -qw net.ipv6.conf.all.disable_ipv6=0
  done

  link client c0 gw wt0
  ns client ip addr add 100.64.0.2/24 dev c0
  ns client ip route add default via 100.64.0.1
  ns client ip addr add fd00:64::2/64 dev c0 nodad
  ns client ip -6 route add default via fd00:64::1
  ns gw ip addr add 100.64.0.1/24 dev wt0
  ns gw ip addr add fd00:64::1/64 dev wt0 nodad

  link gw eth0 isp i-gw
  ns gw ip addr add 192.0.2.2/24 dev eth0
  ns gw ip route add default via 192.0.2.1
  ns gw ip addr add 2001:db8:2::2/64 dev eth0 nodad
  ns gw ip -6 route add default via 2001:db8:2::1
  ns isp ip addr add 192.0.2.1/24 dev i-gw
  ns isp ip addr add 2001:db8:2::1/64 dev i-gw nodad

  link provider eth0 isp i-prov
  ns provider ip addr add 198.18.0.2/24 dev eth0
  ns provider ip route add default via 198.18.0.1
  ns provider ip addr add 2001:db8:18::2/64 dev eth0 nodad
  ns provider ip -6 route add default via 2001:db8:18::1
  ns isp ip addr add 198.18.0.1/24 dev i-prov
  ns isp ip addr add 2001:db8:18::1/64 dev i-prov nodad

  link web eth0 isp i-web
  ns web ip addr add 203.0.113.10/24 dev eth0
  ns web ip route add default via 203.0.113.1
  ns web ip addr add 2001:db8:3::10/64 dev eth0 nodad
  ns web ip -6 route add default via 2001:db8:3::1
  cat >"$WORK/http204" <<'EOF'
#!/bin/sh
cr="$(printf '\r')"
while IFS= read -r line && [ "$line" != "$cr" ] && [ -n "$line" ]; do :; done
printf 'HTTP/1.0 204 No Content\r\n\r\n'
EOF
  chmod +x "$WORK/http204"
  ns web nc -l -k -p 8000 -e "$WORK/http204" >/dev/null 2>&1 &
  printf '{\n    "ip": "198.51.100.7",\n    "success": true,\n    "country": "Ghana",\n    "country_code": "GH",\n    "region": "Greater Accra",\n    "city": "Accra"\n}\n' >"$WORK/ipwho.json"
  printf '%s' '{"success":false,"message":"rate limited"}' >"$WORK/ipwho-fail.json"
  serve 8002 "$WORK/ipwho.json"
  serve 8003 "$WORK/ipwho-fail.json"
  ns isp ip addr add 203.0.113.1/24 dev i-web
  ns isp ip addr add 2001:db8:3::1/64 dev i-web nodad

  ns isp sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
  # Pings the gateway's network neighbour receives straight from the gateway.
  ns isp nft -f - <<'EOF'
table inet count {
	counter lan-direct {}
	chain input {
		type filter hook input priority 0;
		iifname "i-gw" ip daddr 192.0.2.1 icmp type echo-request counter name lan-direct
	}
}
EOF

  ns gw sysctl -qw net.ipv6.conf.all.forwarding=1
  ns gw nft -f - <<'EOF'
table inet netbird_sim {
	chain post {
		type nat hook postrouting priority srcnat + 10;
		iifname "wt0" oifname != "wt0" masquerade
	}
}
EOF

  umask 077
  wg genkey >"$WORK/gw.key"
  wg genkey >"$WORK/provider.key"
  wg pubkey <"$WORK/gw.key" >"$WORK/gw.pub"
  wg pubkey <"$WORK/provider.key" >"$WORK/provider.pub"
  ns provider ip link add wg0 type wireguard
  ns provider wg set wg0 listen-port 51820 private-key <(cat "$WORK/provider.key") \
    peer "$(cat "$WORK/gw.pub")" allowed-ips 10.2.0.2/32,fd10::2/128
  ns provider ip addr add 10.2.0.1/24 dev wg0
  ns provider ip addr add fd10::1/64 dev wg0 nodad
  ns provider ip link set wg0 up
  ns provider sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
  ns provider nft add table inet nat
  ns provider nft add chain inet nat post '{ type nat hook postrouting priority srcnat; }'
  ns provider nft add rule inet nat post oifname eth0 masquerade

  ns web nft -f - <<'EOF'
table inet count {
	counter via-provider {}
	counter via-provider-v6 {}
	counter from-gateway {}
	counter from-gateway-v6 {}
	counter from-overlay {}
	chain input {
		type filter hook input priority 0;
		ip saddr 198.18.0.2 counter name via-provider
		ip6 saddr 2001:db8:18::2 counter name via-provider-v6
		ip saddr 192.0.2.2 counter name from-gateway
		ip6 saddr 2001:db8:2::2 counter name from-gateway-v6
		ip saddr 100.64.0.0/10 counter name from-overlay
		ip6 saddr fd00::/8 counter name from-overlay
	}
}
EOF

  ns client nft -f - <<'EOF'
table inet count {
	counter from-underlay {}
	counter from-tunnel {}
	chain input {
		type filter hook input priority 0;
		ip saddr 192.0.2.0/24 counter name from-underlay
		ip6 saddr 2001:db8:2::/64 counter name from-underlay
		ip saddr 10.2.0.0/24 counter name from-tunnel
		ip6 saddr fd10::/64 counter name from-tunnel
	}
}
EOF
  ns gw nft -f - <<'EOF'
table inet count {
	counter tunnel-in {}
	chain input {
		type filter hook input priority filter + 10;
		iifname "vpn0" icmp type echo-request counter name tunnel-in
		iifname "vpn0" icmpv6 type echo-request counter name tunnel-in
	}
}
EOF

  cat >"$WORK/wg.conf" <<EOF
# Test provider config
[Interface]
# Key for vpn-exit
PrivateKey = $(cat "$WORK/gw.key")
Address = 10.2.0.2/32, fd10::2/128
DNS = 10.2.0.1

[Peer]
PublicKey = $(cat "$WORK/provider.pub")
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 198.18.0.2:51820
EOF
  sed 's|^Address = .*|Address = 10.2.0.2/32|' "$WORK/wg.conf" >"$WORK/v4only.conf"

  # Fails creating kernel WireGuard interfaces, so vpn-exit falls back to wireguard-go.
  mkdir -p "$WORK/nokernel"
  cat >"$WORK/nokernel/ip" <<EOF
#!/bin/sh
case " \$* " in *" type wireguard"*) exit 1 ;; esac
exec $(command -v ip) "\$@"
EOF
  chmod +x "$WORK/nokernel/ip"
  cp "$(command -v wg)" "$WORK/nokernel/wg"
}

counter_value() { # counter_value NS NAME
  ns "$1" nft -j list counter inet count "$2" | sed -n 's/.*"packets": *\([0-9]*\).*/\1/p'
}

netbird_exit_route_on_gw() {
  local op="$1" f
  for f in -4 -6; do
    if [[ "$op" == add ]]; then
      ns gw ip "$f" route add default dev wt0 table 7120
    fi
    ns gw ip "$f" rule "$op" priority 105 lookup main suppress_prefixlength 0
    ns gw ip "$f" rule "$op" priority 110 not fwmark 0x1bd00 lookup 7120
  done
}

serve() {
  cat >"$WORK/serve-$1" <<EOF
#!/bin/sh
cr="\$(printf '\\r')"
while IFS= read -r line && [ "\$line" != "\$cr" ] && [ -n "\$line" ]; do :; done
printf 'HTTP/1.0 200 OK\\r\\n\\r\\n'
cat "$2"
EOF
  chmod +x "$WORK/serve-$1"
  ns web nc -l -k -p "$1" -e "$WORK/serve-$1" >/dev/null 2>&1 &
}

lookup() {
  # shellcheck disable=SC2016 # expanded by the inner shell
  ns gw env VPN_CONFIG="$WORK/wg.conf" VPN_EXIT_STATE_DIR="$WORK/state" EXIT_IP_CHECK_URL="$1" REGION_CHECK_URL="$2" \
    bash -c 'source "$1"; report_exit_ip' lookup "$VPN_EXIT" 2>&1
}

no_leak() { [[ "$(web_count from-gateway)" -eq 0 && "$(web_count from-gateway-v6)" -eq 0 && "$(web_count from-overlay)" -eq 0 ]]; }

run_vpn_exit_raw() {
  ns gw env PATH="${SHIM:+$SHIM:}$PATH" VPN_EXIT_RULE_PRIORITY="${VPN_EXIT_RULE_PRIORITY:-100}" VPN_CONFIG="${CONFIG:-$WORK/wg.conf}" VPN_EXIT_STATE_DIR="$WORK/state" \
    EXIT_IP_CHECK_URL="" VPN_HEALTH_URL="${VPN_HEALTH_URL-http://203.0.113.10:8000/}" VPN_EXIT_SKIP_NETBIRD_CHECK=true VPN_WATCH_INTERVAL=1 "$VPN_EXIT" "$@"
}

netbird_accepts() {
  local chain hook
  while read -r chain hook; do
    case "$hook" in
    forward)
      ns gw nft insert rule inet netbird_vpn_exit "$chain" oifname wt0 ct state established,related accept
      ns gw nft insert rule inet netbird_vpn_exit "$chain" iifname wt0 accept
      ;;
    input) ns gw nft insert rule inet netbird_vpn_exit "$chain" iifname wt0 accept ;;
    esac
  done < <(ns gw nft list table inet netbird_vpn_exit 2>/dev/null |
    awk '/^\tchain /{c=$2} /type filter hook/{for (i = 1; i <= NF; i++) if ($i == "hook") print c, $(i + 1)}')
}

run_vpn_exit() {
  run_vpn_exit_raw "$@" || return
  if [[ "$1" == up ]]; then netbird_accepts; fi
}

warm_up() {
  local pair i
  for pair in "gw 203.0.113.10" "gw 2001:db8:3::10" "provider 203.0.113.10" "provider 2001:db8:3::10"; do
    for ((i = 0; i < 20; i++)); do
      # shellcheck disable=SC2086 # pair is "NS DEST"
      reaches $pair && break
      sleep 0.25
    done
  done
}

main() {
  local i out
  setup
  warm_up
  run_vpn_exit up
  for ((i = 0; i < 20; i++)); do
    reaches client 203.0.113.10 && reaches client 2001:db8:3::10 && break
    sleep 0.25
  done

  reset_counts
  if reaches client 203.0.113.10; then pass "client reaches the internet"; else fail "client cannot reach the internet"; fi
  [[ "$(web_count via-provider)" -gt 0 ]] && pass "client traffic leaves from the provider" ||
    fail "client traffic did not come from the provider"
  no_leak && pass "no client traffic leaves from the gateway's own address" ||
    fail "client traffic leaked from the gateway's own address"

  reset_counts
  reaches client 2001:db8:3::10 && [[ "$(web_count via-provider-v6)" -gt 0 ]] && no_leak &&
    pass "client IPv6 goes through the provider" || fail "client IPv6 did not go through the provider"

  reset_counts
  reaches gw 203.0.113.10 && [[ "$(web_count from-gateway)" -gt 0 && "$(web_count via-provider)" -eq 0 ]] &&
    pass "the gateway's own traffic goes out directly" || fail "the gateway's own traffic did not go out directly"

  if run_vpn_exit health; then pass "health check passes"; else fail "health check fails with a working tunnel"; fi

  out="$(lookup http://203.0.113.10:8001/ http://203.0.113.10:8002/)"
  [[ "$out" == *"using http://203.0.113.10:8002/"* && "$out" == *"exit IP through the provider: 198.51.100.7"* &&
    "$out" == *"exit location: 🇬🇭 Ghana - Greater Accra"* ]] &&
    pass "the exit IP and location come from the region lookup when the IP lookup fails" ||
    fail "the region lookup did not stand in for the IP lookup: $out"
  out="$(lookup http://203.0.113.10:8001/ http://203.0.113.10:8003/)"
  [[ "$out" == *"could not reach http://203.0.113.10:8001/ or http://203.0.113.10:8003/"* && "$out" != *"exit IP"* ]] &&
    pass "a failed region lookup is reported, not used" || fail "a failed region lookup was used: $out"

  ns provider sysctl -qw net.ipv4.ip_forward=0
  out="$(run_vpn_exit health 2>&1)" && fail "health check passes when the provider forwards nothing" || {
    [[ "$out" == *"no internet through the provider tunnel"* ]] &&
      pass "health check fails when the provider forwards nothing" ||
      fail "health check failed for another reason: $out"
  }
  ns provider sysctl -qw net.ipv4.ip_forward=1

  ns isp nft reset counters >/dev/null
  reaches client 192.0.2.1 || true
  [[ "$(counter_value isp lan-direct)" -eq 0 ]] && pass "client cannot reach the gateway's local network directly" ||
    fail "client reached the gateway's local network directly"

  # NetBird's DNS listeners on the gateway would resolve over the normal route.
  local port dns_open=false
  for port in 53 5353 22054 8080; do
    ns gw nc -lk -p "$port" -s 100.64.0.1 -e true >/dev/null 2>&1 &
  done
  sleep 0.5
  for port in 53 5353 22054; do
    ns client nc -z -w 2 100.64.0.1 "$port" 2>/dev/null && dns_open=true
  done
  ns client nc -z -w 2 100.64.0.1 8080 2>/dev/null && ! $dns_open &&
    pass "clients cannot use the gateway's DNS listeners (other ports still work)" ||
    fail "clients reached a DNS listener on the gateway, or the control port failed"
  pkill -f "nc -lk -p" 2>/dev/null || true

  # An attacker on the gateway's network routes the overlay through the gateway.
  # Replies would not come back, so count what arrives instead.
  ns isp ip route add 100.64.0.0/24 via 192.0.2.2
  ns isp ip -6 route add fd00:64::/64 via 2001:db8:2::2
  ns client nft reset counters >/dev/null
  reaches isp 100.64.0.2 || true
  reaches isp fd00:64::2 || true
  [[ "$(counter_value client from-underlay)" -eq 0 ]] && pass "the gateway's local network cannot reach the overlay" ||
    fail "the gateway's local network reached the overlay"
  ns isp ip route del 100.64.0.0/24 via 192.0.2.2
  ns isp ip -6 route del fd00:64::/64 via 2001:db8:2::2

  ns provider wg set wg0 peer "$(cat "$WORK/gw.pub")" allowed-ips 10.2.0.2/32,fd10::2/128,100.64.0.0/24,fd00:64::/64
  ns provider ip route add 100.64.0.0/24 dev wg0
  ns provider ip -6 route add fd00:64::/64 dev wg0
  ns client nft reset counters >/dev/null
  ns gw nft reset counters table inet count >/dev/null
  local d
  for d in 100.64.0.2 fd00:64::2 10.2.0.2 fd10::2; do reaches provider "$d" || true; done
  [[ "$(counter_value client from-tunnel)" -eq 0 && "$(counter_value gw tunnel-in)" -eq 0 ]] &&
    pass "the provider cannot reach the overlay or the gateway" || fail "the provider reached the overlay or the gateway"
  ns provider ip route del 100.64.0.0/24 dev wg0
  ns provider ip -6 route del fd00:64::/64 dev wg0
  ns provider wg set wg0 peer "$(cat "$WORK/gw.pub")" allowed-ips 10.2.0.2/32,fd10::2/128

  netbird_exit_route_on_gw add
  run_vpn_exit up >/dev/null 2>&1
  reset_counts
  reaches client 203.0.113.10 && [[ "$(web_count via-provider)" -gt 0 ]] && no_leak &&
    pass "the provider tunnel stays direct when NetBird routes the gateway elsewhere" ||
    fail "the provider tunnel broke when NetBird routed the gateway elsewhere"
  netbird_exit_route_on_gw del

  reset_counts
  ns gw ip link set vpn0 down
  if reaches client 203.0.113.10 || reaches client 2001:db8:3::10; then fail "client reached the internet with the tunnel down"; fi
  no_leak && pass "kill switch: nothing leaks while the tunnel is down (IPv4 and IPv6)" ||
    fail "kill switch: client traffic leaked while the tunnel was down"
  run_vpn_exit health >/dev/null 2>&1 && fail "health check passes with the tunnel down" ||
    pass "health check fails with the tunnel down"

  reset_counts
  ns gw ip link del vpn0
  if reaches client 203.0.113.10 || reaches client 2001:db8:3::10; then fail "client reached the internet with the tunnel removed"; fi
  no_leak && pass "kill switch: nothing leaks with the tunnel removed (IPv4 and IPv6)" ||
    fail "kill switch: client traffic leaked with the tunnel removed"

  run_vpn_exit up >/dev/null 2>&1
  ns gw ip -4 route del unreachable default table 51820 2>/dev/null || true
  ns gw ip -6 route del unreachable default table 51820 2>/dev/null || true
  ns gw ip link del vpn0 2>/dev/null || true
  reset_counts
  reaches client 203.0.113.10 || reaches client 2001:db8:3::10 || true
  no_leak && pass "kill switch alone stops leaks" || fail "kill switch alone let traffic leak"

  run_vpn_exit up >/dev/null 2>&1
  ns gw nft delete table inet netbird_vpn_exit 2>/dev/null || true
  ns gw ip link del vpn0 2>/dev/null || true
  reset_counts
  reaches client 203.0.113.10 || reaches client 2001:db8:3::10 || true
  no_leak && pass "routing alone stops leaks" || fail "routing alone let traffic leak"

  run_vpn_exit watch >"$WORK/watch.log" 2>&1 &
  WATCH_PID=$!
  for ((i = 0; i < 20; i++)); do
    reaches client 203.0.113.10 && break
    sleep 0.5
  done
  reaches client 203.0.113.10 && pass "watch recreates the tunnel" || {
    fail "watch did not recreate the tunnel"
    cat "$WORK/watch.log"
  }
  stop_watch

  ns gw nft delete table inet netbird_vpn_exit 2>/dev/null || true
  ns gw ip rule del priority 100 2>/dev/null || true
  ns gw ip rule del priority 99 2>/dev/null || true
  run_vpn_exit watch >"$WORK/watch.log" 2>&1 &
  WATCH_PID=$!
  sleep 3
  ns gw nft list table inet netbird_vpn_exit >/dev/null 2>&1 && [[ "$(ns gw ip rule show priority 100)" == *wt0* ]] &&
    [[ "$(ns gw ip rule show priority 99)" == *fwmark* ]] &&
    pass "watch restores removed routing and kill switch rules" ||
    fail "watch did not restore the routing and kill switch rules"
  stop_watch

  sed 's|AllowedIPs = .*|AllowedIPs = 10.0.0.0/8|' "$WORK/wg.conf" >"$WORK/split.conf"
  CONFIG="$WORK/split.conf" run_vpn_exit up >/dev/null 2>&1 && fail "a config without 0.0.0.0/0 was accepted" ||
    pass "a config without 0.0.0.0/0 is refused"

  VPN_EXIT_RULE_PRIORITY=110 run_vpn_exit up >/dev/null 2>&1 &&
    fail "a rule priority after NetBird's rules was accepted" || pass "a rule priority after NetBird's rules is refused"

  # Typos that keep the key on the line, with and without an "=" in it.
  local key out typo leaked=false
  key="$(cat "$WORK/gw.key")"
  for typo in "PrivateKey: $key" "PrivateKey ${key%=}" "Private Key = $key"; do
    awk -v l="$typo" '/^PrivateKey = /{print l; next} {print}' "$WORK/wg.conf" >"$WORK/typo.conf"
    out="$(CONFIG="$WORK/typo.conf" run_vpn_exit up 2>&1 || true)"
    [[ "$out" == *"${key:0:20}"* || "$out" != *"line"* ]] && leaked=true
  done
  ! $leaked && pass "malformed config lines are reported without the private key" ||
    fail "a malformed config line printed the private key"

  sed "/^\[Interface\]/a PostUp = touch $WORK/pwned\nListenPort = 51820" "$WORK/wg.conf" >"$WORK/hooks.conf"
  CONFIG="$WORK/hooks.conf" run_vpn_exit up >/dev/null 2>&1
  [[ ! -e "$WORK/pwned" ]] && [[ "$(ns gw wg show vpn0 listen-port)" != 51820 ]] &&
    pass "PostUp and ListenPort in a provider config are ignored" || fail "a provider config ran PostUp or set ListenPort"

  CONFIG="$WORK/v4only.conf" run_vpn_exit up >/dev/null 2>&1
  reset_counts
  if reaches client 2001:db8:3::10; then fail "client IPv6 reached the internet without IPv6 at the provider"; fi
  reaches client 203.0.113.10 && no_leak && pass "client IPv6 is dropped, not leaked, when the provider has no IPv6" ||
    fail "client IPv6 leaked, or IPv4 broke, when the provider has no IPv6"

  if command -v wireguard-go >/dev/null; then
    SHIM="$WORK/nokernel" run_vpn_exit up >"$WORK/up.log" 2>&1
    reset_counts
    grep -q "userspace WireGuard" "$WORK/up.log" && reaches client 203.0.113.10 &&
      [[ "$(web_count via-provider)" -gt 0 ]] && no_leak &&
      pass "wireguard-go fallback routes through the provider" || fail "wireguard-go fallback did not route through the provider"
    reset_counts
    ns gw ip link del vpn0
    if reaches client 203.0.113.10; then fail "client reached the internet with the wireguard-go tunnel removed"; fi
    no_leak && pass "kill switch holds with wireguard-go" || fail "kill switch leaked with wireguard-go"
  else
    echo "SKIP: wireguard-go is not installed"
  fi

  if ((FAILED)); then
    echo "Some checks failed."
    exit 1
  fi
  echo "All checks passed."
}

main "$@"
