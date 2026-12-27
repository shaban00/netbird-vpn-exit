#!/usr/bin/env bash

# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
FAILED=0
KEY="A1B2C3D4-E5F6-4711-8899-AABBCCDDEEFF"
CLI="$WORK/cli/netbird-vpn-exit"

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

pass() { echo "PASS: $*"; }
fail() {
  echo "FAIL: $*"
  FAILED=1
}

pty_add() {
  {
    sleep 1; printf '%s' "$2"
    sleep 1; printf '%s' "$3"
    sleep 2; printf '%s\r' "$1"
    sleep 1; printf '\r'
    sleep 8
  } | env -i PATH="$WORK/bin:$PATH" HOME="$WORK" TERM=xterm TMPDIR="$WORK/tmp" STUB_LOG="$WORK/stub.log" \
    VPN_EXIT_DIR="$WORK/opt" VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" NB_SETUP_KEY="$KEY" \
    NB_MANAGEMENT_URL=https://netbird.example.com script -qec "bash $ROOT/install.sh add" /dev/null >"$WORK/pty-$1.out" 2>&1 || true
}

check_pty_add() {
  cmp -s "$WORK/opt/$1/wg.conf" "$WORK/src/proton-us.conf" && pass "a config pasted $2 is installed" || {
    fail "a config pasted $2 was not installed"
    tr -d '\r' <"$WORK/pty-$1.out" | grep -v PrivateKey | tail -15
  }
  grep -q "Config pasted: $(grep -c . "$WORK/src/proton-us.conf") lines (hidden)" "$WORK/pty-$1.out" &&
    pass "a config pasted $2 is confirmed on screen with its line count" ||
    fail "a config pasted $2 was not confirmed on screen"
  ! grep -qF "${key_line:0:20}" "$WORK/pty-$1.out" && pass "a private key pasted $2 is not shown on screen" ||
    fail "a private key pasted $2 was shown on screen"
  [[ -z "$(ls -A "$WORK/tmp")" ]] && pass "the temporary copy of a config pasted $2 is removed" ||
    fail "the temporary copy of a config pasted $2 was left behind"
}

setup() {
  mkdir -p "$WORK/bin" "$WORK/src"
  cat >"$WORK/bin/docker" <<'EOF'
#!/usr/bin/env bash
log="$STUB_LOG"
if [[ "$1" == compose ]]; then
  [[ "$2" == version ]] && exit 0
  file="$3" project="$5"
  shift 5
  echo "compose $project $*" >>"$log"
  case "$1" in
  up) cp "$(dirname "$file")/.env" "$STUB_LOG.env.$(grep -c '^compose .* up' "$log")" ;;
  ps) echo "stub-container" ;;
  exec)
    # The JSON status lists other peers first, each with its own netbirdIp.
    if [[ " $* " == *" --ipv4 "* ]]; then echo "100.92.0.5"; else
      echo '{"peers":{"details":[{"fqdn":"laptop.netbird.cloud","netbirdIp":"100.92.0.9","connectionType":"P2P","latency":{"ms":4}},{"fqdn":"phone.netbird.cloud","connectionType":"Relayed"},{"fqdn":"tv.netbird.cloud","connectionType":"-"}]},"fqdn":"vpn-exit.netbird.cloud","netbirdIp":"100.92.0.5/16"}'
    fi
    ;;
  logs)
    echo "vpn-exit: exit IP through the provider: 198.51.100.7"
    echo "vpn-exit: exit location: 🇬🇧 United Kingdom - England"
    ;;
  esac
  exit 0
fi
if [[ "$1" == inspect ]]; then
  health="$(cat "$(dirname "$log")/health" 2>/dev/null || echo healthy)"
  if [[ "$3" == *compose.project* ]]; then
    for id in "${@:4}"; do echo "netbird-vpn-exit-${id#stub-} $health"; done
  else
    echo "$health"
  fi
  exit 0
fi
if [[ "$1" == ps ]]; then
  for d in "$VPN_EXIT_DIR"/*/; do
    [[ -f "$d/docker-compose.yml" ]] && echo "netbird-vpn-exit-$(basename "$d") stub-$(basename "$d")"
  done
  exit 0
fi
[[ "$1" == exec ]] && exec "$0" compose -f none -p direct exec "${@:2}"
exit 0
EOF
  cp "$ROOT/install.sh" "$WORK/release-install.sh"
  cat >"$WORK/bin/curl" <<EOF
#!/usr/bin/env bash
[[ " \$* " == *" -K - "* ]] && exec "$WORK/bin/api" "\$@"
echo "download \$*" >>"\$STUB_LOG"
url="\${*: -1}"
[[ "\$url" == *missing* ]] && exit 22
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == -o ]]; then
    case "\$url" in
    *install.sh) cp "$WORK/release-install.sh" "\$2" ;;
    *) cp "$ROOT/docker-compose.yml" "\$2" ;;
    esac
  fi
  shift
done
EOF
  cat >"$WORK/bin/api" <<'EOF'
#!/usr/bin/env bash
dir="$(dirname "$STUB_LOG")/api"
mkdir -p "$dir"
echo "$*" >>"$dir/argv"
token="$(sed -n 's/^header = "Authorization: Token \(.*\)"$/\1/p')"
method=GET data="" url="${*: -1}"
while [[ $# -gt 0 ]]; do
  case "$1" in
  -X) method="$2" && shift ;;
  --data-binary) data="$2" && shift ;;
  esac
  shift
done
path="${url#*/api}"
echo "$method $path $data" >>"$dir/calls"
reply() { printf '%s\n%s' "$2" "$1"; exit 0; }
count() { local n=$(($(cat "$dir/$1" 2>/dev/null || echo 0) + 1)); echo "$n" >"$dir/$1"; echo "$n"; }
[[ "$token" == good-token || "$token" == new-token ]] || reply 401 '{"message":"token invalid"}'
case "$method $path" in
"GET /exit-nodes") reply 200 '[]' ;;
"POST /setup-keys") n="$(count keys)" && reply 200 "{\"auto_groups\":[],\"expires\":\"$(date -u -d '+30 days' +%FT%TZ)\",\"id\":\"sk$n\",\"key\":\"API-KEY-000$n\",\"name\":\"k\"}" ;;
"GET /peers?ip=100.92.0.5") reply 200 '[{"connected":true,"groups":[{"id":"grp-all","name":"All"}],"hostname":"h","id":"peer-123","ip":"100.92.0.5"}]' ;;
"POST /exit-nodes") n="$(count exits)" && reply 200 "{\"auto_apply\":false,\"enabled\":true,\"id\":\"exit-$n\",\"name\":\"n\",\"peers\":[{\"enabled\":true,\"metric\":100,\"peer_id\":\"peer-123\"}]}" ;;
"GET /exit-nodes/exit-"*)
  e="$(cat "$dir/enabled-${path##*/}" 2>/dev/null || echo true)"
  reply 200 "{\"auto_apply\":false,\"description\":\"d\",\"enabled\":$e,\"id\":\"${path##*/}\",\"name\":\"n\",\"peers\":[{\"enabled\":true,\"metric\":100,\"peer_id\":\"peer-123\"}]}" ;;
"PUT /exit-nodes/exit-"*)
  grep -o '"enabled":[a-z]*' <<<"${data%%\"peers\"*}" | cut -d: -f2 >"$dir/enabled-${path##*/}"
  reply 200 "$data" ;;
"DELETE /exit-nodes/"* | "DELETE /peers/"*) reply 200 '{}' ;;
esac
reply 404 '{"message":"not found"}'
EOF
  cat >"$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$STUB_LOG"
[[ "$1" == is-system-running ]] && echo running
exit 0
EOF
  chmod +x "$WORK/bin/docker" "$WORK/bin/curl" "$WORK/bin/api" "$WORK/bin/systemctl"

  cat >"$WORK/src/proton-us.conf" <<'EOF'
[Interface]
PrivateKey = cGxhY2Vob2xkZXIta2V5LW5vdC1hLXJlYWwtb25lLTEyMzQ=
Address = 10.2.0.2/32
DNS = 10.2.0.1

[Peer]
PublicKey = c2VydmVyLXB1YmxpYy1rZXktcGxhY2Vob2xkZXItMTIzNDU=
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 203.0.113.10:51820
EOF
  sed 's|AllowedIPs = .*|AllowedIPs = 10.0.0.0/8|' "$WORK/src/proton-us.conf" >"$WORK/src/split.conf"

  mkdir -p "$WORK/downloads"
  cp "$ROOT/install.sh" "$WORK/downloads/install.sh"
  printf 'services:\n  rogue:\n    image: evil/image\n' >"$WORK/downloads/docker-compose.yml"
}

install() {
  local script="$1"
  shift
  env -i PATH="$WORK/bin:$PATH" HOME="$WORK" STUB_LOG="$WORK/stub.log" VPN_EXIT_DIR="$WORK/opt" VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" \
    NETBIRD_NON_INTERACTIVE=true VPN_EXIT_CONFIG="$WORK/src/proton-us.conf" NB_SETUP_KEY="$KEY" \
    NB_MANAGEMENT_URL=https://netbird.example.com "$@" bash "$script" add </dev/null >"$WORK/out" 2>&1
}

cli() { # cli ARGS...: runs the installed netbird-vpn-exit command from /.
  (cd / && env -i PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/stub.log" VPN_EXIT_DIR="$WORK/opt" VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" \
    NETBIRD_NON_INTERACTIVE=true "$CLI" "$@" </dev/null >"$WORK/out" 2>&1)
}

mode() { stat -c %a "$1"; }

# api_add ARGS...: a non-interactive add against the fake API, in its own base directory.
api_add() {
  : >"$WORK/stub.log"
  env -i PATH="$WORK/bin:$PATH" HOME="$WORK" STUB_LOG="$WORK/stub.log" VPN_EXIT_DIR="$WORK/api-opt" VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" \
    NETBIRD_NON_INTERACTIVE=true VPN_EXIT_CONFIG="$WORK/src/proton-us.conf" \
    NB_MANAGEMENT_URL=https://netbird.example.com "$@" bash "$ROOT/install.sh" add </dev/null >"$WORK/out" 2>&1
}

# api_cli ENV... COMMAND: runs a command against the fake API's base directory.
api_cli() {
  env -i PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/stub.log" VPN_EXIT_DIR="$WORK/api-opt" VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" \
    NETBIRD_NON_INTERACTIVE=true "${@:1:$#-1}" bash "$ROOT/install.sh" "${@: -1}" </dev/null >"$WORK/out" 2>&1
}

api_tests() {
  local api="$WORK/api" saved="$WORK/api-opt/.netbird-api"
  if api_add VPN_EXIT_NAME=api1 NB_API_TOKEN=good-token; then pass "add with an access token succeeds"; else
    fail "add with an access token failed"
    cat "$WORK/out"
  fi
  grep -q "^POST /setup-keys .*\"type\":\"reusable\".*\"ephemeral\":false" "$api/calls" &&
    grep -q "^NB_SETUP_KEY=API-KEY-0001$" "$WORK/stub.log.env.1" && ! grep -q NB_SETUP_KEY "$WORK/api-opt/api1/.env" &&
    pass "the token creates a reusable setup key that registers the peer, then leaves .env" ||
    fail "the token did not create and use a reusable setup key"
  grep -q '^POST /exit-nodes {"name":"🇬🇧 United Kingdom - England",.*"auto_apply":false,"peers":\[{"peer_id":"peer-123","metric":100,"enabled":true}\]}$' "$api/calls" &&
    grep -q '"description":"Internet traffic leaves through the VPN server 203.0.113.10:51820 (exit IP 198.51.100.7)"' "$api/calls" &&
    [[ "$(cat "$WORK/api-opt/api1/exit-node-id")" == exit-1 && "$(cat "$WORK/api-opt/api1/peer-id")" == peer-123 ]] &&
    pass "the exit node is created for the peer, named after where it exits, not auto-applied" ||
    fail "the exit node was not created as expected: $(grep exit-nodes "$api/calls" | tail -1)"
  grep -q 'Destination: the exit node "United Kingdom - England"' "$WORK/out" && ! grep -q "Add Route" "$WORK/out" &&
    ! grep -qP '\x{1F1E6}' "$WORK/out" 2>/dev/null && ! grep -q '🇬🇧' "$WORK/out" &&
    pass "the summary only asks for an access policy" || fail "the summary still asks for a route"
  [[ "$(mode "$saved")" == 600 ]] && grep -q "^NB_API_TOKEN=good-token$" "$saved" && grep -q "^NB_SETUP_KEY=API-KEY-0001$" "$saved" &&
    pass "the token and setup key are saved for later adds, root only" || fail "the token and setup key were not saved privately"
  ! grep -q good-token "$api/argv" "$WORK/out" "$WORK/stub.log" && ! grep -q API-KEY-0001 "$WORK/out" &&
    pass "the token is not on curl's command line, and neither secret is printed" || fail "a secret leaked"

  api_add VPN_EXIT_NAME=api2 || cat "$WORK/out"
  [[ "$(grep -c '^POST /setup-keys' "$api/calls")" == 1 ]] && grep -q "Using the saved access token" "$WORK/out" &&
    grep -q "Using the saved setup key" "$WORK/out" && grep -q '^POST /exit-nodes {"name":"🇬🇧 United Kingdom - England #2"' "$api/calls" &&
    pass "a later add reuses the saved token and setup key" || fail "a later add did not reuse the saved token and key"

  sed -i 's/^NB_SETUP_KEY_EXPIRES=.*/NB_SETUP_KEY_EXPIRES=1000/' "$saved"
  api_add VPN_EXIT_NAME=api3 || cat "$WORK/out"
  [[ "$(grep -c '^POST /setup-keys' "$api/calls")" == 2 ]] && grep -q "^NB_SETUP_KEY=API-KEY-0002$" "$saved" &&
    pass "an expired setup key is replaced with a new one" || fail "an expired setup key was not replaced"

  api_add VPN_EXIT_NAME=api4 NB_API_TOKEN=wrong-token && fail "a rejected token was accepted"
  grep -q "access token was rejected (401)" "$WORK/out" && [[ ! -e "$WORK/api-opt/api4" ]] &&
    pass "a rejected token stops add before anything is made" || fail "a rejected token did not stop add"

  local key_before
  key_before="$(grep '^NB_SETUP_KEY=' "$saved")"
  api_cli NB_API_TOKEN=wrong-token update-token && fail "update-token accepted a rejected token"
  grep -q "access token was rejected (401)" "$WORK/out" && grep -q "^NB_API_TOKEN=good-token$" "$saved" &&
    pass "update-token refuses a rejected token and keeps the saved one" || fail "a rejected token replaced the saved one"
  if api_cli NB_API_TOKEN=new-token update-token; then pass "update-token succeeds"; else
    fail "update-token failed"
    cat "$WORK/out"
  fi
  grep -q "^NB_API_TOKEN=new-token$" "$saved" && grep -q "^$key_before$" "$saved" && [[ "$(mode "$saved")" == 600 ]] &&
    grep -q "Saved the new access token for https://netbird.example.com" "$WORK/out" && ! grep -q new-token "$WORK/out" &&
    pass "update-token saves the new token privately and keeps the setup key" || fail "update-token did not save the token as expected"

  monitor_tests

  (cd / && env -i PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/stub.log" VPN_EXIT_DIR="$WORK/api-opt" VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" \
    NETBIRD_NON_INTERACTIVE=true bash "$ROOT/install.sh" remove api1 </dev/null >"$WORK/out" 2>&1)
  grep -q "^DELETE /exit-nodes/exit-1 " "$api/calls" && grep -q "^DELETE /peers/peer-123 " "$api/calls" &&
    grep -q "its exit node (United Kingdom - England) and its peer" "$WORK/out" && [[ ! -e "$WORK/api-opt/api1" ]] &&
    pass "remove deletes the exit node and the peer in NetBird" || {
    fail "remove did not delete the exit node and peer"
    cat "$WORK/out"
  }
}

monitor_tests() {
  local api="$WORK/api" i
  grep -q "^ExecStart=$CLI monitor$" "$WORK/systemd/netbird-vpn-exit-monitor.service" &&
    grep -q "^OnUnitActiveSec=1min$" "$WORK/systemd/netbird-vpn-exit-monitor.timer" &&
    grep -q "^systemctl enable --now netbird-vpn-exit-monitor.timer$" "$WORK/stub.log" &&
    pass "add with a token installs the monitor timer" || fail "the monitor timer was not installed"

  echo false >"$api/enabled-exit-2"
  api_cli monitor
  [[ ! -e "$WORK/api-opt/api1/auto-disabled" ]] && ! grep -q "^PUT " "$api/calls" &&
    pass "monitor leaves healthy exit nodes alone" || fail "monitor changed a healthy exit node"

  echo unhealthy >"$WORK/health"
  api_cli monitor
  grep -q '^PUT /exit-nodes/exit-1 {"auto_apply":false,"description":"d","enabled":false,"id":"exit-1","name":"n","peers":\[{"enabled":true,' "$api/calls" &&
    [[ -e "$WORK/api-opt/api1/auto-disabled" ]] && grep -q "api1: unhealthy; disabled its exit node" "$WORK/out" &&
    pass "monitor disables an unhealthy exit node, changing only its own enabled field" || {
    fail "monitor did not disable the unhealthy exit node"
    cat "$WORK/out"
  }
  ! grep -q "^PUT /exit-nodes/exit-2" "$api/calls" && [[ ! -e "$WORK/api-opt/api2/auto-disabled" ]] &&
    pass "monitor leaves an exit node turned off by hand alone" || fail "monitor touched an exit node turned off by hand"
  api_cli list
  grep -q "^api1 .*unhealthy (off)" "$WORK/out" && grep -q "^(off): disabled in NetBird while unhealthy" "$WORK/out" &&
    pass "list marks exit nodes the monitor turned off" || fail "list does not mark disabled exit nodes"

  echo healthy >"$WORK/health"
  for ((i = 1; i < 3; i++)); do api_cli monitor; done
  [[ "$(cat "$api/enabled-exit-1")" == false ]] &&
    pass "monitor waits for several healthy checks before enabling" || fail "monitor enabled the exit node too soon"
  api_cli monitor
  [[ "$(cat "$api/enabled-exit-1")" == true && "$(cat "$api/enabled-exit-2")" == false ]] &&
    [[ ! -e "$WORK/api-opt/api1/auto-disabled" ]] && grep -q "api1: healthy again; enabled its exit node." "$WORK/out" &&
    pass "monitor enables the exit node once healthy, and only the ones it disabled" || {
    fail "monitor did not enable the recovered exit node"
    cat "$WORK/out"
  }
}

main() {
  setup

  env -i PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/stub.log" VPN_EXIT_DIR="$WORK/opt" VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" \
    bash "$ROOT/install.sh" </dev/null >"$WORK/out" 2>&1 || true
  [[ -x "$CLI" && ! -e "$WORK/opt" && ! -s "$WORK/stub.log" ]] && grep -q "sudo netbird-vpn-exit add" "$WORK/out" &&
    pass "install.sh with no arguments only installs the command" || fail "install.sh with no arguments did more than install"
  cli && grep -q "^Usage:" "$WORK/out" && pass "netbird-vpn-exit with no arguments shows help" ||
    fail "netbird-vpn-exit with no arguments did not show help"
  local h helped=true
  for h in -h --help help "add -h" "remove --help"; do
    # shellcheck disable=SC2086 # h holds a command and a flag
    if ! su nobody -s /bin/sh -c "bash $ROOT/install.sh $h" >"$WORK/out" 2>&1 || ! grep -q "^Usage:" "$WORK/out"; then
      echo "  no help for: $h"
      helped=false
    fi
  done
  $helped && [[ ! -e "$WORK/opt" ]] && pass "-h, --help, help and COMMAND -h show help, without root" ||
    fail "help is missing or needs root"
  rm -f "$CLI"

  : >"$WORK/stub.log"
  if install "$ROOT/install.sh"; then pass "non-interactive install succeeds"; else
    fail "non-interactive install failed"
    cat "$WORK/out"
  fi
  local dir="$WORK/opt/proton-us"
  [[ "$(mode "$dir")" == 700 && "$(mode "$dir/.env")" == 600 && "$(mode "$dir/wg.conf")" == 600 ]] &&
    pass "instance directory is 700, .env and wg.conf are 600" ||
    fail "permissions: dir $(mode "$dir") .env $(mode "$dir/.env") wg.conf $(mode "$dir/wg.conf")"
  grep -q "^NB_SETUP_KEY=$KEY$" "$WORK/stub.log.env.1" && ! grep -q NB_SETUP_KEY "$dir/.env" &&
    [[ -f "$WORK/stub.log.env.2" ]] && ! grep -q NB_SETUP_KEY "$WORK/stub.log.env.2" &&
    pass "the setup key registers the peer, then leaves .env and the container" ||
    fail "the setup key stayed on disk or in the container"
  grep -q "Auto apply: off" "$WORK/out" && grep -q "Access Control > Policies > Add Policy" "$WORK/out" &&
    pass "the summary covers the route, Auto apply and the access policy" ||
    fail "the summary misses Auto apply or the access policy"
  ! grep -rq "$KEY" "$WORK/out" && pass "the setup key is not printed" || fail "the setup key was printed"
  cmp -s "$dir/docker-compose.yml" "$ROOT/docker-compose.yml" && pass "a checkout uses its own compose file" ||
    fail "a checkout did not use its own compose file"
  grep -q "^NB_HOST_PORT=51820$" "$dir/.env" && pass "first exit node gets port 51820" || fail "first exit node port is wrong"
  [[ -x "$CLI" && "$(mode "$CLI")" == 755 && "$(stat -c %u "$CLI")" == 0 ]] && cmp -s "$CLI" "$ROOT/install.sh" &&
    pass "the first run installs the netbird-vpn-exit command (root, 755)" || fail "the netbird-vpn-exit command was not installed"
  cli list && grep -q "proton-us" "$WORK/out" && pass "netbird-vpn-exit runs from any directory" ||
    fail "netbird-vpn-exit did not run from another directory"

  : >"$WORK/stub.log"
  install "$WORK/downloads/install.sh" VPN_EXIT_NAME=second || true
  ! grep -q rogue "$WORK/opt/second/docker-compose.yml" 2>/dev/null && grep -q "^download" "$WORK/stub.log" &&
    pass "a downloaded install.sh ignores an unrelated docker-compose.yml next to it" ||
    fail "install.sh used an unrelated docker-compose.yml"
  [[ "$(cat "$dir/route-name")" == "🇬🇧 United Kingdom - England" && "$(cat "$WORK/opt/second/route-name")" == "🇬🇧 United Kingdom - England #2" ]] &&
    grep -q "Name (Network Identifier): United Kingdom - England #2" "$WORK/out" &&
    pass "the route is named after where it exits, with #2 for a second one there" ||
    fail "route names: '$(cat "$dir/route-name" 2>/dev/null)' and '$(cat "$WORK/opt/second/route-name" 2>/dev/null)'"
  grep -q "^NB_HOST_PORT=51821$" "$WORK/opt/second/.env" && pass "second exit node gets the next port" ||
    fail "second exit node port is wrong"

  # A failed download leaves no half-made exit node, so the same name works again.
  if install "$WORK/downloads/install.sh" VPN_EXIT_NAME=retry VPN_EXIT_COMPOSE_URL=https://example.com/missing.yml; then
    fail "add succeeded without a compose file"
  fi
  [[ ! -e "$WORK/opt/retry" ]] && install "$WORK/downloads/install.sh" VPN_EXIT_NAME=retry &&
    pass "a failed download leaves nothing behind, and a retry with the same name works" ||
    fail "a failed download left $WORK/opt/retry behind, or the retry failed"

  # A config naming its server (as Proton does) with a generic file name is named after that server.
  { echo "[Interface]"; echo "# NetShield = 1"; sed -n '/^PrivateKey/,/^DNS/p' "$WORK/src/proton-us.conf"
    echo; echo "[Peer]"; echo "# US-GA#354"; sed -n '/^PublicKey/,$p' "$WORK/src/proton-us.conf"; } >"$WORK/src/wg0.conf"
  install "$ROOT/install.sh" VPN_EXIT_CONFIG="$WORK/src/wg0.conf" NB_HOSTNAME= || true
  grep -q "^NB_HOSTNAME=vpn-exit-us-ga-354$" "$WORK/opt/us-ga-354/.env" 2>/dev/null &&
    pass "a config naming its server defaults to that server (us-ga-354)" ||
    fail "a config naming its server did not default to that server"
  cp "$WORK/src/proton-us.conf" "$WORK/src/wg1.conf"
  install "$ROOT/install.sh" VPN_EXIT_CONFIG="$WORK/src/wg1.conf" || true
  [[ -d "$WORK/opt/exit" ]] && pass "a generic file name without a location defaults to 'exit'" ||
    fail "a generic file name was used as the name"
  grep -q "add 10.2.0.1 as a nameserver" "$WORK/out" && grep -q "It answers only through this exit node" "$WORK/out" &&
    pass "the DNS note says a private provider resolver answers only through the exit node" ||
    fail "the DNS note for a private resolver is wrong"

  # A pasted config (saved as wg.conf) named by its provider header, with a public resolver.
  mkdir -p "$WORK/src/torguard"
  { echo "# TorGuard WireGuard Config"; sed '/^DNS/s/=.*/= 1.1.1.1/' "$WORK/src/proton-us.conf"; } >"$WORK/src/torguard/wg.conf"
  install "$ROOT/install.sh" VPN_EXIT_CONFIG="$WORK/src/torguard/wg.conf" NB_HOSTNAME= || true
  [[ -d "$WORK/opt/torguard" ]] && grep -q "add 1.1.1.1 as a nameserver" "$WORK/out" && ! grep -q "answers only" "$WORK/out" &&
    pass "a config with a provider header defaults to the provider's name, and a public resolver gets no tunnel-only note" ||
    fail "the provider header or the public resolver note is wrong: $(ls "$WORK/opt")"
  install "$ROOT/install.sh" VPN_EXIT_CONFIG="$WORK/src/torguard/wg.conf" NB_HOSTNAME= || true
  [[ -d "$WORK/opt/torguard-2" ]] && pass "a second config from the same provider defaults to torguard-2" ||
    fail "a taken default name was not numbered: $(ls "$WORK/opt")"
  cli remove torguard-2 && cli remove torguard || fail "could not remove the TorGuard test exit nodes"

  # The config piped in on stdin, with Windows line endings.
  mkdir -p "$WORK/tmp"
  sed 's/$/\r/' "$WORK/src/proton-us.conf" |
    env -i PATH="$WORK/bin:$PATH" HOME="$WORK" TMPDIR="$WORK/tmp" STUB_LOG="$WORK/stub.log" VPN_EXIT_DIR="$WORK/opt" \
      VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" NETBIRD_NON_INTERACTIVE=true VPN_EXIT_CONFIG=- VPN_EXIT_NAME=piped NB_SETUP_KEY="$KEY" \
      NB_MANAGEMENT_URL=https://netbird.example.com bash "$ROOT/install.sh" add >"$WORK/out" 2>&1 || cat "$WORK/out"
  cmp -s "$WORK/opt/piped/wg.conf" "$WORK/src/proton-us.conf" && [[ -z "$(ls -A "$WORK/tmp")" ]] &&
    pass "a config piped on stdin is installed and its temporary copy removed" ||
    fail "a config piped on stdin was not installed cleanly"

  # The config pasted or typed at the prompt, in a real terminal, with pauses like
  # a person. The last paste has no trailing newline and no Ctrl-D, like a paste
  # of the whole Proton page straight into the path prompt.
  if command -v script >/dev/null; then
    local key_line
    key_line="$(grep PrivateKey "$WORK/src/proton-us.conf" | cut -d= -f2- | tr -d ' ')"
    pty_add pasted "$(printf '\r')" "$(tr '\n' '\r' <"$WORK/src/proton-us.conf"; printf '\004')"
    check_pty_add pasted "after Enter"
    pty_add direct "$(tr '\n' '\r' <"$WORK/src/proton-us.conf" | head -c -1)" ""
    check_pty_add direct "straight into the path prompt"
    pty_add typed "$(printf '%s' "$WORK/src/proton-us.confx"; printf '\177\r')" ""
    cmp -s "$WORK/opt/typed/wg.conf" "$WORK/src/proton-us.conf" &&
      pass "a typed path, corrected with backspace, is used" || fail "a typed path with a backspace was not used"
  else
    echo "SKIP: script (util-linux) is not installed; paste test not run"
  fi

  # list: one aligned row per exit node, with its port, however long the names.
  cli list
  local header row_port
  header="$(head -1 "$WORK/out")"
  row_port="$(grep "^us-ga-354 " "$WORK/out" | head -1)"
  [[ "$header" == "NAME"*PEER*PROVIDER*PORT*STATUS*CONNECTIONS*"ROUTE NAME" ]] &&
    grep -q "^proton-us .*51820/udp .*healthy  1 direct, 1 relayed  United Kingdom - England$" "$WORK/out" &&
    grep -q "^second .*51821/udp " "$WORK/out" && grep -q "^Opening UDP 51820-51828 lets clients" "$WORK/out" &&
    [[ "$(awk 'NR==1{print index($0,"PORT")}' "$WORK/out")" == "$(awk -v r="$row_port" 'BEGIN{print index(r,"/udp")-5}')" ]] &&
    pass "list shows each exit node's port in aligned columns" || {
    fail "list output is wrong"
    cat "$WORK/out"
  }

  install "$ROOT/install.sh" VPN_EXIT_NAME=proton-us && fail "an existing name was overwritten" || pass "an existing name is refused"

  install "$ROOT/install.sh" VPN_EXIT_NAME=../../escape || true
  [[ ! -e "$WORK/escape" && ! -e "$WORK/opt/../escape" && -d "$WORK/opt/escape" ]] &&
    pass "a name with ../ stays inside the base directory" || fail "a name with ../ escaped the base directory"

  local bad refused=true
  # shellcheck disable=SC2016 # literal $(...) is the attack
  for bad in 'NB_SETUP_KEY=abc$(touch /tmp/pwned)' 'NB_SETUP_KEY=abc def' 'NB_SETUP_KEY=' \
    'NB_HOSTNAME=a b' 'NB_HOSTNAME=x$(id)' 'NB_HOSTNAME=-bad' \
    'NB_MANAGEMENT_URL=http://netbird.example.com' 'NB_MANAGEMENT_URL=https://x.example.com/$(id)' \
    'NB_MANAGEMENT_URL=https://x.example.com VPN_EXIT_IMAGE=evil' "VPN_EXIT_CONFIG=$WORK/src/split.conf" \
    "VPN_EXIT_CONFIG=$WORK/src/missing.conf"; do
    if install "$ROOT/install.sh" VPN_EXIT_NAME=bad "$bad"; then
      echo "  accepted: $bad"
      refused=false
    fi
    rm -rf "$WORK/opt/bad"
  done
  $refused && [[ ! -e /tmp/pwned ]] && pass "unsafe setup keys, peer names, URLs and configs are refused" ||
    fail "unsafe input was accepted"

  # shellcheck disable=SC2016 # $name is install.sh text, not this script's
  sed 's/log "Updating \$name\.\.\."/log "Updating $name with release v2..."/' "$ROOT/install.sh" >"$WORK/release-install.sh"
  local env_sum
  env_sum="$(cat "$dir/.env" "$dir/wg.conf" | sha256sum)"
  { cat "$ROOT/docker-compose.yml"; echo "# old release"; } >"$dir/docker-compose.yml"
  : >"$WORK/stub.log"
  cli update proton-us && grep -q "with release v2" "$CLI" && grep -q "Updating proton-us with release v2" "$WORK/out" &&
    pass "update installs the latest netbird-vpn-exit and continues in it" ||
    fail "update did not continue in the latest netbird-vpn-exit"
  cmp -s "$dir/docker-compose.yml" "$ROOT/docker-compose.yml" && [[ "$(mode "$dir/docker-compose.yml")" == 644 ]] &&
    [[ "$(cat "$dir/.env" "$dir/wg.conf" | sha256sum)" == "$env_sum" && "$(mode "$dir/.env")" == 600 ]] &&
    grep -q "^compose netbird-vpn-exit-proton-us up" "$WORK/stub.log" &&
    pass "update replaces the compose file, keeps .env and wg.conf, and restarts" ||
    fail "update did not refresh the compose file, or changed .env or wg.conf"

  { cat "$ROOT/docker-compose.yml"; echo "# old release"; } >"$dir/docker-compose.yml"
  : >"$WORK/stub.log"
  (cd / && env -i PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/stub.log" VPN_EXIT_DIR="$WORK/opt" VPN_EXIT_CLI_PATH="$CLI" VPN_EXIT_SYSTEMD_DIR="$WORK/systemd" \
    NETBIRD_NON_INTERACTIVE=true VPN_EXIT_COMPOSE_URL=https://example.com/missing.yml "$CLI" update </dev/null >"$WORK/out" 2>&1) &&
    fail "update succeeded without a compose file"
  grep -q "# old release" "$dir/docker-compose.yml" && ! grep -q "^compose " "$WORK/stub.log" &&
    pass "a failed compose download changes no exit node" || fail "a failed compose download changed an exit node"
  cp "$ROOT/docker-compose.yml" "$dir/docker-compose.yml"

  printf '#!/usr/bin/env bash\nif then fi (\n' >"$WORK/release-install.sh"
  cli update proton-us || true
  grep -q "with release v2" "$CLI" && bash -n "$CLI" && pass "a broken download does not replace netbird-vpn-exit" ||
    fail "a broken download replaced netbird-vpn-exit"
  cp "$ROOT/install.sh" "$WORK/release-install.sh"
  cli install && fail "install is still a command" || pass "install is not a command (install.sh installs)"

  cli status ../proton-us && fail "status accepted a path" || pass "status refuses names that are paths"
  cli remove ../opt/proton-us && fail "remove accepted a path" || pass "remove refuses names that are paths"
  cli list && grep -q "United Kingdom - England #2$" "$WORK/out" && pass "list shows the route names" ||
    fail "list does not show the route names"
  # A node added before route names gets one on update; one that has a name keeps it.
  rm "$dir/route-name"
  cli update && [[ "$(cat "$dir/route-name")" == "🇬🇧 United Kingdom - England" ]] &&
    [[ "$(cat "$WORK/opt/second/route-name")" == "🇬🇧 United Kingdom - England #2" ]] &&
    pass "update names a route that has no name and keeps existing names" ||
    fail "update route names: '$(cat "$dir/route-name" 2>/dev/null)'"
  cli remove second && grep -q "exit node (United Kingdom - England #2)" "$WORK/out" && [[ ! -e "$WORK/opt/second" && -d "$WORK/opt/proton-us" ]] &&
    pass "remove deletes only the named exit node" || fail "remove deleted the wrong thing"

  api_tests

  if ((FAILED)); then
    echo "Some checks failed."
    exit 1
  fi
  echo "All checks passed."
}

main "$@"
