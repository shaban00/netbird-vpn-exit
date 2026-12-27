#!/usr/bin/env bash
#
# netbird-vpn-exit: installs and manages NetBird exit nodes that send traffic
# through a VPN provider. Run with -h for the commands.
#
#   curl -fsSLO https://github.com/shaban00/netbird-vpn-exit/releases/latest/download/install.sh
#   sudo bash install.sh            installs the netbird-vpn-exit command
#   sudo netbird-vpn-exit add       adds an exit node

set -euo pipefail

REPO="shaban00/netbird-vpn-exit"
BASE_DIR="${VPN_EXIT_DIR:-/opt/netbird-vpn-exit}"
IMAGE="${VPN_EXIT_IMAGE:-ghcr.io/shaban00/netbird-vpn-exit:latest}"
COMPOSE_URL="${VPN_EXIT_COMPOSE_URL:-https://github.com/${REPO}/releases/latest/download/docker-compose.yml}"
SCRIPT_URL="${VPN_EXIT_SCRIPT_URL:-https://github.com/${REPO}/releases/latest/download/install.sh}"
CLI_NAME="netbird-vpn-exit"
CLI_PATH="${VPN_EXIT_CLI_PATH:-/usr/local/bin/$CLI_NAME}"
DEFAULT_MANAGEMENT_URL="https://api.netbird.io"
FIRST_PORT=51820
SYSTEMD_DIR="${VPN_EXIT_SYSTEMD_DIR:-/etc/systemd/system}"
MONITOR_UNIT="$CLI_NAME-monitor"
MONITOR_HEALTHY_RUNS=3

log() { printf '\n%s\n' "$*"; }

WORK_DIR=""
NEW_DIR=""
cleanup() {
  { stty echo icanon </dev/tty; } 2>/dev/null || true
  [[ -n "$WORK_DIR" ]] && rm -rf "$WORK_DIR"
  [[ -n "$NEW_DIR" ]] && rm -rf "$NEW_DIR"
  return 0
}
trap cleanup EXIT

make_work_dir() {
  [[ -n "$WORK_DIR" ]] && return 0
  WORK_DIR="$(mktemp -d)"
  chmod 700 "$WORK_DIR"
}

clean_pasted() {
  sed -i -e 's/\r$//' -e 's/\x1b\[20[01]~//g' "$1"
}

# read_pasted_config: reads a pasted config from the terminal, without
# echoing the private key, and prints the path of the file it wrote.
read_pasted_config() {
  local file="$WORK_DIR/wg.conf"
  tty_available || die "VPN_EXIT_CONFIG is required in non-interactive mode."
  printf '%s\n' "Paste the config now. It is not shown on screen." >/dev/tty
  { stty -echo -icanon min 1 time 0 </dev/tty; } 2>/dev/null || true
  receive_paste "$file"
  printf '%s' "$file"
}

# receive_paste FILE [START]: reads a paste from the terminal (echo and line editing already off) into FILE
receive_paste() {
  local file="$1" line="${2:-}" more n=0 last=false
  (umask 077 && : >"$file")
  printf '  Pasting (hidden)...' >/dev/tty
  while ! $last; do
    more=""
    if [[ -n "$line" || -s "$file" ]]; then
      IFS= read -r -t 1 more </dev/tty || last=true
    else
      IFS= read -r more </dev/tty || last=true
    fi
    line+="$more"
    if [[ "$line" == *$'\x04'* ]]; then
      line="${line%%$'\x04'*}"
      last=true
    fi
    if [[ -n "$line" ]] || ! $last; then printf '%s\n' "$line" >>"$file"; fi
    if [[ -n "${line//[[:space:]]/}" ]]; then
      n=$((n + 1))
      printf '\r\033[K  Pasting (hidden)... %d lines' "$n" >/dev/tty
    fi
    line=""
  done
  { stty echo icanon </dev/tty; } 2>/dev/null || true
  clean_pasted "$file"
  printf '\r\033[K  \342\234\223 Config pasted: %s lines (hidden)\n' "$(grep -c . "$file" || true)" >/dev/tty
}

read_config_answer() {
  local file="$WORK_DIR/wg.conf" value="" c
  printf '%s: ' "Provider's WireGuard config (paste it, or enter a file path)" >/dev/tty
  { stty -echo -icanon min 1 time 0 </dev/tty; } 2>/dev/null || true
  while IFS= read -r -n1 c </dev/tty; do
    [[ -z "$c" || "$c" == $'\x04' ]] && break
    if [[ -z "$value" && "$c" == [\[#$'\e'] ]]; then
      printf '\n' >/dev/tty
      receive_paste "$file" "$c"
      printf '%s' "$file"
      return
    fi
    case "$c" in
      $'\x7f' | $'\b') [[ -n "$value" ]] && value="${value%?}" && printf '\b \b' >/dev/tty ;;
      *) value+="$c" && printf '%s' "$c" >/dev/tty ;;
    esac
  done
  { stty echo icanon </dev/tty; } 2>/dev/null || true
  printf '\n' >/dev/tty
  if [[ -z "$value" ]]; then
    read_pasted_config
  else
    printf '%s' "$value"
  fi
}

read_stdin_config() {
  local file="$WORK_DIR/wg.conf"
  (umask 077 && cat >"$file")
  clean_pasted "$file"
  printf '%s' "$file"
}
die() {
  echo "ERROR: $*" >&2
  exit 1
}

tty_available() {
  [[ "${NETBIRD_NON_INTERACTIVE:-}" == "true" ]] && return 1
  { true </dev/tty; } 2>/dev/null
}

read_value() {
  local env_name="$1" prompt="$2" default="${3:-}" value="${!1:-}"
  if [[ -n "$value" ]]; then
    printf '%s' "$value"
    return
  fi
  if tty_available; then
    if [[ -n "$default" ]]; then
      printf '%s [%s]: ' "$prompt" "$default" >/dev/tty
    else
      printf '%s: ' "$prompt" >/dev/tty
    fi
    read -r value </dev/tty
    printf '%s' "${value:-$default}"
    return
  fi
  [[ -n "$default" ]] || die "$env_name is required in non-interactive mode."
  printf '%s' "$default"
}

read_secret() {
  local env_name="$1" prompt="$2" value="${!1:-}" char
  if [[ -n "$value" ]]; then
    printf '%s' "$value"
    return
  fi
  tty_available || die "$env_name is required in non-interactive mode."
  printf '%s: ' "$prompt" >/dev/tty
  while IFS= read -rsn1 char </dev/tty; do
    case "$char" in
    "") break ;;
    $'\x7f' | $'\b')
      if [[ -n "$value" ]]; then
        value="${value%?}"
        printf '\b \b' >/dev/tty
      fi
      ;;
    *)
      value+="$char"
      printf '*' >/dev/tty
      ;;
    esac
  done
  printf '\n' >/dev/tty
  printf '%s' "$value"
}

check_host() {
  [[ "$(uname -s)" == Linux ]] || die "exit nodes run on Linux."
  [[ $EUID -eq 0 ]] || die "run as root: sudo $CLI_NAME"
  command -v docker >/dev/null || die "Docker is required: https://docs.docker.com/engine/install/"
  docker compose version >/dev/null 2>&1 || die "Docker Compose v2 (docker compose) is required."
}

check_piped_sudo_rs() {
  [[ -f "${BASH_SOURCE[0]}" ]] && return 0
  if [[ ! -t 0 && -n "${SUDO_USER:-}" ]] && tty_available && [[ "$(sudo --version 2>/dev/null)" == *sudo-rs* ]]; then
    die "This sudo (sudo-rs) hangs when the script is piped in. Download it first:
  curl -fsSLO https://github.com/${REPO}/releases/latest/download/install.sh
  sudo bash install.sh"
  fi
}

ensure_wireguard_module() {
  if modprobe wireguard 2>/dev/null || [[ -d /sys/module/wireguard ]]; then
    [[ -f /etc/modules-load.d/wireguard.conf ]] || echo wireguard >/etc/modules-load.d/wireguard.conf
    return
  fi
  echo "The wireguard kernel module is not available: the provider tunnel will use wireguard-go (slower)."
}

validate_config() {
  local file="$1" allowed
  [[ -r "$file" ]] || die "cannot read $file."
  grep -qiE '^[[:space:]]*\[Interface\]' "$file" || die "$file has no [Interface] section: is it a WireGuard config?"
  grep -qiE '^[[:space:]]*PrivateKey[[:space:]]*=' "$file" || die "$file has no PrivateKey."
  grep -qiE '^[[:space:]]*\[Peer\]' "$file" || die "$file has no [Peer] section."
  grep -qiE '^[[:space:]]*Endpoint[[:space:]]*=' "$file" || die "$file has no Endpoint."
  allowed=",$(grep -iE '^[[:space:]]*AllowedIPs[[:space:]]*=' "$file" | cut -d= -f2- | tr -d ' \r' | paste -sd,),"
  [[ "$allowed" == *",0.0.0.0/0,"* || ("$allowed" == *",0.0.0.0/1,"* && "$allowed" == *",128.0.0.0/1,"*) ]] ||
    die "$file: AllowedIPs must include 0.0.0.0/0. Download a config that routes all traffic."
}

config_endpoint() {
  grep -iE '^[[:space:]]*Endpoint[[:space:]]*=' "$1" | head -1 | cut -d= -f2- | tr -d ' \r'
}

sanitize_name() {
  local n="${1,,}"
  n="${n%.conf}"
  n="$(printf '%s' "$n" | tr -c 'a-z0-9-' '-' | sed -E 's/-+/-/g; s/^-//; s/-$//')"
  printf '%s' "${n:0:40}"
}

exit_description() {
  local server provider
  server="$(config_server "$1")"
  provider="$(config_provider "$1")"
  printf 'Internet traffic leaves through the %sVPN server %s%s' \
    "${provider:+$provider }" "${server:-$(config_endpoint "$1")}" "${2:+ (exit IP $2)}"
}

# config_server CONFIG: the server named in a comment such as # US-GA#354, as
# Proton writes it. Empty without one.
config_server() {
  sed -nE 's/^#[[:space:]]*([A-Za-z]{2}(-[A-Za-z0-9]+)*#[0-9]+)[[:space:]]*$/\1/p' "$1" | head -1
}

# config_provider CONFIG: the provider named in a header comment such as
# # TorGuard WireGuard Config. Empty without one.
config_provider() {
  local provider
  provider="$(sed -nE '1,5s/^#[[:space:]]*([A-Za-z][A-Za-z0-9]*)[[:space:]]+([A-Za-z0-9]+[[:space:]]+)*WireGuard\b.*/\1/Ip' "$1" | head -1)"
  [[ "${provider,,}" == wireguard ]] || printf '%s' "$provider"
}

suggest_name() {
  unique_instance_name "$(config_name "$1")"
}

# unique_instance_name NAME: NAME, or NAME-2, NAME-3... when it is taken here.
unique_instance_name() {
  local candidate="$1" n=2
  while [[ -e "$BASE_DIR/$candidate" ]]; do
    candidate="$1-$n"
    n=$((n + 1))
  done
  printf '%s' "$candidate"
}

# config_name CONFIG: the server it names (us-ga-354), else its file name
# unless generic, else its provider, else "exit".
config_name() {
  local config="$1" server provider file
  server="$(config_server "$config")"
  provider="$(config_provider "$config")"
  if [[ -n "$server" ]]; then
    sanitize_name "${provider:+$provider-}$server"
    return
  fi
  file="$(sanitize_name "$(basename "$config")")"
  case "$file" in
  "" | wg | wg[0-9] | wireguard | config | vpn | client) file="" ;;
  esac
  [[ -z "$file" ]] && file="$(sanitize_name "$provider")"
  printf '%s' "${file:-exit}"
}

instances() {
  local d
  for d in "$BASE_DIR"/*/; do
    [[ -f "$d/docker-compose.yml" ]] && basename "$d"
  done
  return 0
}

instance_dir() {
  local name="$1"
  [[ "$name" =~ ^[a-z0-9-]+$ && -f "$BASE_DIR/$name/docker-compose.yml" ]] ||
    die "no exit node named '$name'. See: sudo $CLI_NAME list"
  printf '%s' "$BASE_DIR/$name"
}

compose() {
  local name="$1"
  shift
  docker compose -f "$BASE_DIR/$name/docker-compose.yml" -p "netbird-vpn-exit-$name" "$@"
}

env_value() {
  sed -n "s/^$2=//p" "$1/.env" 2>/dev/null | head -1
}

port_in_use() {
  local port="$1" d
  [[ -n "$(ss -Hlun "sport = :$port" 2>/dev/null)" ]] && return 0
  for d in "$BASE_DIR"/*/; do
    [[ "$(env_value "$d" NB_HOST_PORT)" == "$port" ]] && return 0
  done
  return 1
}

free_port() {
  local port="$FIRST_PORT"
  while port_in_use "$port"; do port=$((port + 1)); done
  printf '%s' "$port"
}

install_cli() {
  local src="$1"
  bash -n "$src" 2>/dev/null || die "$src is not a valid script."
  if [[ -e "$CLI_PATH" ]] && cmp -s "$src" "$CLI_PATH"; then
    return 0
  fi
  install -D -o root -g root -m 755 "$src" "$CLI_PATH"
  echo "Installed the $CLI_NAME command: $CLI_PATH"
}

ensure_cli() {
  local self="${BASH_SOURCE[0]}" tmp
  if [[ -f "$self" ]]; then
    install_cli "$self"
    return
  fi
  tmp="$(mktemp)"
  if curl -fsSL --proto '=https' -o "$tmp" "$SCRIPT_URL"; then
    install_cli "$tmp"
  else
    echo "WARNING: could not download $SCRIPT_URL; the $CLI_NAME command was not installed." >&2
  fi
  rm -f "$tmp"
}

update_cli() {
  local tmp rc=1
  tmp="$(mktemp)"
  if ! curl -fsSL --proto '=https' -o "$tmp" "$SCRIPT_URL"; then
    echo "WARNING: could not download $SCRIPT_URL; keeping the current $CLI_NAME." >&2
  elif ! bash -n "$tmp" 2>/dev/null; then
    echo "WARNING: the downloaded $CLI_NAME is not a valid script; keeping the current one." >&2
  elif ! cmp -s "$tmp" "$CLI_PATH"; then
    install_cli "$tmp" && rc=0
  fi
  rm -f "$tmp"
  return "$rc"
}

fetch_compose() {
  local dest="$1" here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || here=""
  if [[ -n "$here" && -f "$here/docker-compose.yml" && -f "$here/rootfs/usr/local/bin/vpn-exit" ]]; then
    cp "$here/docker-compose.yml" "$dest"
  else
    curl -fsSL --proto '=https' -o "$dest" "$COMPOSE_URL" || die "could not download $COMPOSE_URL."
  fi
}

wait_healthy() {
  local name="$1" id status i
  id="$(compose "$name" ps -q vpn-exit)"
  [[ -n "$id" ]] || return 1
  for ((i = 0; i < 60; i++)); do
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || true)"
    case "$status" in
    healthy) return 0 ;;
    exited | dead) return 1 ;;
    esac
    sleep 3
  done
  return 1
}

route_name_taken() {
  local f
  for f in "$BASE_DIR"/*/route-name; do
    [[ -f "$f" && "$(<"$f")" == "$1" ]] && return 0
  done
  return 1
}

unique_route_name() {
  local candidate="$1" n=1
  while route_name_taken "$candidate"; do
    n=$((n + 1))
    candidate="$1 #$n"
  done
  printf '%s' "$candidate"
}

save_route_name() {
  local dir="$BASE_DIR/$1" location
  if [[ -s "$dir/route-name" ]]; then
    cat "$dir/route-name"
    return
  fi
  location="$(compose "$1" logs 2>/dev/null | sed -n 's/.*exit location: //p' | tail -1 | tr -d '[:cntrl:]')"
  [[ -n "$location" ]] || return 0
  unique_route_name "$location" | tee "$dir/route-name"
  echo >>"$dir/route-name"
}

API_FILE="$BASE_DIR/.netbird-api"
SETUP_KEY_DAYS=30
API_URL=""
API_TOKEN=""
API_STATUS=""
API_BODY=""

api() {
  local out data=()
  API_STATUS="" API_BODY=""
  [[ -n "${3:-}" ]] && data=(-H 'Content-Type: application/json' --data-binary "$3")
  out="$(printf 'header = "Authorization: Token %s"\n' "$API_TOKEN" |
    curl -sS --proto '=https' -K - -X "$1" -H 'Accept: application/json' "${data[@]}" \
      -w '\n%{http_code}' "${API_URL%/}/api$2")" || return 1
  API_STATUS="${out##*$'\n'}"
  API_BODY="${out%$'\n'*}"
  [[ "$API_STATUS" == 2* ]]
}

json_string() {
  grep -o "\"$1\":\"[^\"]*\"" | head -1 | cut -d'"' -f4
}

api_value() {
  sed -n "s/^$1=//p" "$API_FILE" 2>/dev/null | head -1
}

save_api() {
  mkdir -p "$BASE_DIR" || die "cannot create $BASE_DIR."
  (
    umask 077
    cat >"$API_FILE" <<EOF
NB_MANAGEMENT_URL=$API_URL
NB_API_TOKEN=$API_TOKEN
NB_SETUP_KEY=${1:-}
NB_SETUP_KEY_EXPIRES=${2:-}
EOF
  ) || die "cannot write $API_FILE."
}

use_api_token() {
  local token="${NB_API_TOKEN:-}" saved=false
  API_URL="$1"
  if [[ -z "$token" && "$(api_value NB_MANAGEMENT_URL)" == "$API_URL" ]]; then
    token="$(api_value NB_API_TOKEN)"
    [[ -n "$token" ]] && saved=true
  fi
  if [[ -z "$token" ]]; then
    [[ -z "${NB_SETUP_KEY:-}" ]] && tty_available || return 1
    echo "An access token lets this command create the setup key and the exit node."
    token_help
    echo "Leave it empty to enter a setup key instead and create the exit node yourself."
    token="$(read_secret NB_API_TOKEN "Access token")"
    [[ -n "$token" ]] || return 1
  fi
  API_TOKEN="$token"
  check_api_token "$saved"
  if $saved; then
    echo "Using the saved access token for $API_URL."
  else
    save_api_token
  fi
}

token_help() {
  echo "In the NetBird dashboard: Users > Service Users > Create Service User (role Admin),"
  echo "then open it and Create Access Token."
}

check_api_token() {
  api GET /exit-nodes && return 0
  case "$API_STATUS" in
  401 | 403) die "the access token was rejected ($API_STATUS). Create a new one for an Admin service user$($1 && echo ", since the saved one may have expired, and run: sudo $CLI_NAME update-token")." ;;
  404) die "$API_URL has no exit nodes API. It needs NetBird 0.86 or newer." ;;
  *) die "could not reach the NetBird API at $API_URL${API_STATUS:+ (HTTP $API_STATUS)}." ;;
  esac
}

save_api_token() {
  if [[ "$(api_value NB_MANAGEMENT_URL)" == "$API_URL" ]]; then
    save_api "$(api_value NB_SETUP_KEY)" "$(api_value NB_SETUP_KEY_EXPIRES)"
  else
    save_api
  fi
}

cmd_update_token() {
  local url="${NB_MANAGEMENT_URL:-$(api_value NB_MANAGEMENT_URL)}"
  [[ -n "$url" ]] || die "no saved management URL. Run: sudo NB_MANAGEMENT_URL=https://... $CLI_NAME update-token"
  API_URL="${url%/}"
  [[ -n "${NB_API_TOKEN:-}" ]] || token_help
  API_TOKEN="$(read_secret NB_API_TOKEN "New access token for $API_URL")"
  [[ -n "$API_TOKEN" ]] || die "no access token entered."
  check_api_token false
  save_api_token
  echo "Saved the new access token for $API_URL."
  ensure_monitor
}

api_setup_key() {
  local key expires now
  now="$(date +%s)"
  key="$(api_value NB_SETUP_KEY)"
  expires="$(api_value NB_SETUP_KEY_EXPIRES)"
  if [[ -n "$key" && "$expires" =~ ^[0-9]+$ ]] && ((expires > now + 86400)); then
    echo "Using the saved setup key (expires $(date -d "@$expires" +%F))." >&2
    printf '%s' "$key"
    return
  fi
  api POST /setup-keys "{\"name\":\"netbird-vpn-exit $(hostname -s)\",\"type\":\"reusable\",\"expires_in\":$((SETUP_KEY_DAYS * 86400)),\"auto_groups\":[],\"usage_limit\":0,\"ephemeral\":false}" ||
    die "could not create a setup key (HTTP $API_STATUS): $API_BODY"
  key="$(json_string key <<<"$API_BODY")"
  expires="$(date -d "$(json_string expires <<<"$API_BODY")" +%s 2>/dev/null || echo $((now + SETUP_KEY_DAYS * 86400)))"
  [[ "$key" =~ ^[A-Za-z0-9-]+$ ]] || die "the API returned no setup key."
  save_api "$key" "$expires"
  echo "Created a reusable setup key (expires $(date -d "@$expires" +%F)); later adds reuse it." >&2
  printf '%s' "$key"
}

create_exit_node() {
  local dir="$BASE_DIR/$1" ip="" peer="" i body
  for ((i = 0; i < 10; i++)); do
    ip="$(compose "$1" exec -T vpn-exit netbird status --ipv4 2>/dev/null </dev/null | tr -d '[:space:]')"
    ip="${ip%%/*}"
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && api GET "/peers?ip=$ip"; then
      # Group objects come before the peer's own id.
      # shellcheck disable=SC2001 # a regex, not a fixed string
      peer="$(sed 's/"groups":\[[^]]*\]//g' <<<"$API_BODY" | json_string id)"
      [[ -n "$peer" ]] && break
    fi
    sleep 3
  done
  [[ -n "$peer" ]] || { echo "WARNING: could not find the peer ${ip:+($ip) }in NetBird." >&2; return 1; }
  printf '%s\n' "$peer" >"$dir/peer-id"
  body="{\"name\":\"$2\",\"description\":\"$3\",\"enabled\":true,\"auto_apply\":false,\"peers\":[{\"peer_id\":\"$peer\",\"metric\":100,\"enabled\":true}]}"
  if ! api POST /exit-nodes "$body"; then
    echo "WARNING: could not create the exit node (HTTP $API_STATUS): $(plain "$API_BODY")" >&2
    return 1
  fi
  json_string id <<<"$API_BODY" >"$dir/exit-node-id"
  echo >>"$dir/exit-node-id"
  [[ -s "$dir/exit-node-id" ]]
}

EXIT_NODE_ENABLED=""
read_exit_node() {
  EXIT_NODE_ENABLED=""
  api GET "/exit-nodes/$1" || return 1
  local top
  top="${API_BODY%%\"peers\":\[*}${API_BODY#*\"peers\":\[*\]}"
  [[ "$(grep -o '"enabled":' <<<"$top" | wc -l)" == 1 ]] || return 1
  EXIT_NODE_ENABLED="$(grep -o '"enabled":\(true\|false\)' <<<"$top" | cut -d: -f2)"
  [[ -n "$EXIT_NODE_ENABLED" ]]
}

set_exit_node_enabled() {
  local current pre after peers
  read_exit_node "$1" || return 1
  current="$EXIT_NODE_ENABLED"
  [[ "$current" == "$2" ]] && return 0
  pre="${API_BODY%%\"peers\":\[*}"
  after="${API_BODY#*\"peers\":\[*\]}"
  peers="${API_BODY:${#pre}:$((${#API_BODY} - ${#pre} - ${#after}))}"
  if [[ "$pre" == *"\"enabled\":$current"* ]]; then
    pre="${pre/\"enabled\":$current/\"enabled\":$2}"
  else
    after="${after/\"enabled\":$current/\"enabled\":$2}"
  fi
  api PUT "/exit-nodes/$1" "$pre$peers$after"
}

node_health() {
  local id
  id="$(compose "$1" ps -q vpn-exit 2>/dev/null || true)"
  [[ -n "$id" ]] || { echo stopped; return; }
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || echo unknown
}

monitor_node() {
  local dir="$BASE_DIR/$1" id health marker streak
  marker="$dir/auto-disabled"
  id="$(head -1 "$dir/exit-node-id" 2>/dev/null || true)"
  [[ -n "$id" && "$(env_value "$dir" NB_MANAGEMENT_URL)" == "$API_URL" ]] || return 0
  health="$(node_health "$1")"
  case "$health" in
  starting) return 0 ;;
  healthy)
    [[ -f "$marker" ]] || return 0
    streak=$(($(cat "$marker" 2>/dev/null || echo 0) + 1))
    if ((streak < MONITOR_HEALTHY_RUNS)); then
      echo "$streak" >"$marker"
    elif set_exit_node_enabled "$id" true || [[ "$API_STATUS" == 404 ]]; then
      rm -f "$marker"
      echo "$1: healthy again; enabled its exit node."
    else
      echo "WARNING: $1: could not enable its exit node (HTTP $API_STATUS)." >&2
    fi
    ;;
  *)
    if [[ -f "$marker" ]]; then
      echo 0 >"$marker"
      return 0
    fi
    read_exit_node "$id" || {
      echo "WARNING: $1: could not read its exit node (HTTP $API_STATUS)." >&2
      return 0
    }
    [[ "$EXIT_NODE_ENABLED" == true ]] || return 0
    if set_exit_node_enabled "$id" false; then
      echo 0 >"$marker"
      echo "$1: $health; disabled its exit node until it recovers."
    else
      echo "WARNING: $1: could not disable its exit node (HTTP $API_STATUS)." >&2
    fi
    ;;
  esac
}

cmd_monitor() {
  API_URL="$(api_value NB_MANAGEMENT_URL)" API_TOKEN="$(api_value NB_API_TOKEN)"
  [[ -n "$API_URL" && -n "$API_TOKEN" ]] || return 0
  exec 9>"$BASE_DIR/.monitor.lock"
  if command -v flock >/dev/null; then flock -n 9 || return 0; fi
  local name
  while read -r name; do
    [[ -n "$name" ]] && monitor_node "$name"
  done < <(instances)
}

ensure_monitor() {
  [[ -n "$(api_value NB_API_TOKEN)" ]] && command -v systemctl >/dev/null || return 0
  [[ "$(systemctl is-system-running 2>/dev/null || true)" != offline ]] || return 0
  local service timer changed=false
  service="[Unit]
Description=Disable $CLI_NAME exit nodes while they are unhealthy
After=docker.service

[Service]
Type=oneshot
Environment=VPN_EXIT_DIR=$BASE_DIR
ExecStart=$CLI_PATH monitor"
  timer="[Unit]
Description=Check $CLI_NAME exit nodes every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target"
  mkdir -p "$SYSTEMD_DIR"
  if [[ "$(cat "$SYSTEMD_DIR/$MONITOR_UNIT.service" 2>/dev/null)" != "$service" ]]; then
    printf '%s\n' "$service" >"$SYSTEMD_DIR/$MONITOR_UNIT.service" && changed=true
  fi
  if [[ "$(cat "$SYSTEMD_DIR/$MONITOR_UNIT.timer" 2>/dev/null)" != "$timer" ]]; then
    printf '%s\n' "$timer" >"$SYSTEMD_DIR/$MONITOR_UNIT.timer" && changed=true
  fi
  if $changed; then systemctl daemon-reload; fi
  systemctl enable --now "$MONITOR_UNIT.timer" >/dev/null 2>&1 ||
    echo "WARNING: could not start $MONITOR_UNIT.timer; unhealthy exit nodes stay enabled." >&2
}

cmd_add() {
  check_piped_sudo_rs
  ensure_cli
  ensure_wireguard_module

  local config name dir management_url setup_key hostname port default_url="$DEFAULT_MANAGEMENT_URL" other
  make_work_dir
  if [[ -z "${VPN_EXIT_CONFIG:-}" ]] && tty_available; then
    config="$(read_config_answer)"
  else
    config="$(read_value VPN_EXIT_CONFIG "Path to the provider's WireGuard config file" "")"
  fi
  if [[ "$config" == - ]]; then
    config="$(read_stdin_config)"
  fi
  # shellcheck disable=SC2088 # matching a literal ~/ the user typed
  if [[ "$config" == "~/"* ]]; then
    local home="$HOME"
    [[ -n "${SUDO_USER:-}" ]] && home="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    config="$home/${config#\~/}"
  fi
  validate_config "$config"
  echo "Provider server: $(config_endpoint "$config")"

  name="$(sanitize_name "$(read_value VPN_EXIT_NAME "Name for this exit node" "$(suggest_name "$config")")")"
  [[ -n "$name" ]] || die "the name must contain letters or digits."
  dir="$BASE_DIR/$name"
  [[ ! -e "$dir" ]] || die "an exit node named '$name' exists. Remove it first, or pick another name."

  other="$(instances | head -1)"
  [[ -n "$other" ]] && default_url="$(env_value "$BASE_DIR/$other" NB_MANAGEMENT_URL)"
  management_url="$(read_value NB_MANAGEMENT_URL "NetBird management URL" "${default_url:-$DEFAULT_MANAGEMENT_URL}")"
  [[ "$management_url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]] ||
    die "the management URL must look like https://netbird.example.com (https, no path)."
  local use_api=false
  if use_api_token "${management_url%/}"; then
    use_api=true
  fi
  if [[ -n "${NB_SETUP_KEY:-}" ]] || ! $use_api; then
    $use_api || echo "Create a setup key in the NetBird dashboard (Setup Keys). Do not make it ephemeral."
    setup_key="$(read_secret NB_SETUP_KEY "Setup key")"
  else
    setup_key="$(api_setup_key)"
  fi
  [[ "$setup_key" =~ ^[A-Za-z0-9-]+$ ]] || die "the setup key must contain only letters, digits and dashes."
  hostname="$(read_value NB_HOSTNAME "Peer name in the NetBird dashboard (pick it as the exit node by this name)" "vpn-exit-$name")"
  [[ "$hostname" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] ||
    die "the peer name may contain only letters, digits and dashes."
  port="$(free_port)"

  fetch_compose "$WORK_DIR/docker-compose.yml"
  log "Creating $dir..."
  install -d -m 700 "$dir"
  NEW_DIR="$dir"
  install -m 644 "$WORK_DIR/docker-compose.yml" "$dir/docker-compose.yml"
  install -m 600 "$config" "$dir/wg.conf"
  (
    umask 077
    cat >"$dir/.env" <<EOF
NB_SETUP_KEY=$setup_key
NB_MANAGEMENT_URL=$management_url
NB_HOSTNAME=$hostname
NB_HOST_PORT=$port
VPN_EXIT_IMAGE=$IMAGE
EOF
  )

  log "Starting the exit node..."
  NEW_DIR=""
  compose "$name" up -d || die "Docker could not start the exit node. Clean up with: netbird-vpn-exit remove $name"
  if ! wait_healthy "$name"; then
    compose "$name" logs --tail 40 >&2 || true
    die "the exit node did not become healthy; see the logs above. Files are in $dir. Clean up with: netbird-vpn-exit remove $name"
  fi

  sed -i '/^NB_SETUP_KEY=/d' "$dir/.env"
  compose "$name" up -d
  if ! wait_healthy "$name"; then
    compose "$name" logs --tail 40 >&2 || true
    die "the exit node did not come back without the setup key; see the logs above."
  fi

  local exit_ip route_name shown route_line created=false
  exit_ip="$(compose "$name" logs 2>/dev/null | sed -n 's/.*exit IP through the provider: //p' | tail -1)"
  route_name="$(save_route_name "$name")"
  shown="$(plain "${route_name:-$hostname}")"
  if $use_api; then
    log "Creating the exit node in NetBird..."
    create_exit_node "$name" "${route_name:-$hostname}" "$(exit_description "$config" "$exit_ip")" && created=true
    ensure_monitor
  fi
  if $created; then
    cat <<EOF

==========================================
Exit node '$name' is running
==========================================

NetBird peer:  $hostname
Exit node:     $shown
Provider:      $(config_endpoint "$config")${exit_ip:+ (exit IP $exit_ip)}
Direct port:   $port/udp. Opening it in the cloud firewall lets clients on strict
               networks (symmetric NAT) connect directly. Others do without it.

Next, give people access in the NetBird dashboard:
  Access Control > Policies > Add Policy
  Source: the users' groups. Destination: the exit node "$shown".
  Without a policy nobody can use it.

Files:   $dir
Status:  sudo $CLI_NAME status $name
EOF
    print_dns_note "$config"
    return
  fi
  if [[ -n "$route_name" ]]; then
    route_line="     Name (Network Identifier): $shown"
  else
    route_line="     Name (Network Identifier): where it exits, e.g. the provider's server"
  fi
  cat <<EOF

==========================================
Exit node '$name' is running
==========================================

NetBird peer:  $hostname
Provider:      $(config_endpoint "$config")${exit_ip:+ (exit IP $exit_ip)}
Direct port:   $port/udp. Opening it in the cloud firewall lets clients on strict
               networks (symmetric NAT) connect directly. Others do without it.

Next, in the NetBird dashboard:
  1. Network Routing > Routes > Add Route > Exit Node
$route_line
     Routing peer: $hostname. Distribution groups: who may use it.
     Auto apply: off, so people choose the exit node instead of having it forced on.
  2. Access Control > Policies > Add Policy
     Source: the same groups. Destination: the peer $hostname. Protocol: All.
     Without this policy the exit node does not show up on their devices.

Files:   $dir
Status:  sudo $CLI_NAME status $name
EOF
  print_dns_note "$config"
}

plain() {
  local ri=$'\xF0\x9F\x87' lo=$'\xA6' hi=$'\xBF'
  LC_ALL=C sed "s/${ri}[${lo}-${hi}]//g; s/^ *//" <<<"$1"
}

print_dns_note() {
  local dns
  dns="$(grep -iE '^[[:space:]]*DNS[[:space:]]*=' "$1" | head -1 | cut -d= -f2- | tr -d ' \r' | cut -d, -f1)"
  [[ -n "$dns" ]] || return 0
  cat <<EOF

DNS: clients keep their own resolvers, and a home router's is not reached
through the exit node. To keep lookups in the tunnel, add $dns as a nameserver
for the same groups (DNS > Nameservers).$(is_private_ipv4 "$dns" && echo " It answers only through this exit node.")
EOF
}

# is_private_ipv4 ADDR: ADDR is in 10/8, 172.16/12, 192.168/16 or 100.64/10.
is_private_ipv4() {
  [[ "$1" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]
}

print_table() {
  local -a widths=() fields
  local row i
  for row in "${ROWS[@]}"; do
    IFS=$'\t' read -ra fields <<<"$row"
    for i in "${!fields[@]}"; do
      ((${#fields[i]} > ${widths[i]:-0})) && widths[i]=${#fields[i]}
    done
  done
  for row in "${ROWS[@]}"; do
    IFS=$'\t' read -ra fields <<<"$row"
    for i in "${!fields[@]}"; do
      if ((i < ${#fields[@]} - 1)); then
        printf '%-*s  ' "${widths[i]}" "${fields[i]}"
      else
        printf '%s\n' "${fields[i]}"
      fi
    done
  done
}

cmd_list() {
  local name dir id project status port conns ports=() names=()
  local -A ids=() health=()
  while read -r name; do
    [[ -n "$name" ]] && names+=("$name")
  done < <(instances)
  if ((${#names[@]} == 0)); then
    echo "No exit nodes yet. Add one with: sudo $CLI_NAME add"
    return
  fi
  while read -r project id; do
    [[ -n "$id" ]] && ids["${project#netbird-vpn-exit-}"]="$id"
  done < <(docker ps --filter label=com.docker.compose.service=vpn-exit \
    --format '{{.Label "com.docker.compose.project"}} {{.ID}}' 2>/dev/null || true)
  if ((${#ids[@]})); then
    while read -r project status; do
      health["${project#netbird-vpn-exit-}"]="$status"
    done < <(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}} {{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${ids[@]}" 2>/dev/null || true)
  fi
  make_work_dir
  for name in "${names[@]}"; do
    [[ -n "${ids[$name]:-}" ]] && peer_connections "${ids[$name]}" >"$WORK_DIR/list-$name" &
  done
  wait
  ROWS=($'NAME\tPEER\tPROVIDER\tPORT\tSTATUS\tCONNECTIONS\tROUTE NAME')
  for name in "${names[@]}"; do
    dir="$BASE_DIR/$name"
    status="stopped" conns="-"
    id="${ids[$name]:-}"
    if [[ -n "$id" ]]; then
      status="${health[$name]:-unknown}"
      conns="$(cat "$WORK_DIR/list-$name" 2>/dev/null || echo -)"
    fi
    [[ -f "$dir/auto-disabled" ]] && status+=" (off)"
    port="$(env_value "$dir" NB_HOST_PORT)"
    ports+=("${port:-51820}")
    ROWS+=("$name"$'\t'"$(env_value "$dir" NB_HOSTNAME)"$'\t'"$(config_endpoint "$dir/wg.conf")"$'\t'"${port:-51820}/udp"$'\t'"$status"$'\t'"$conns"$'\t'"$(plain "$(cat "$dir/route-name" 2>/dev/null || echo -)")")
  done
  print_table
  if compgen -G "$BASE_DIR/*/auto-disabled" >/dev/null; then
    echo
    echo "(off): disabled in NetBird while unhealthy; enabled again after ${MONITOR_HEALTHY_RUNS} healthy minutes."
  fi
  cat <<EOF

Opening UDP $(port_ranges "${ports[@]}") lets clients on strict networks (symmetric NAT)
connect directly. Others connect directly without it.
EOF
}

peer_connections() {
  local json direct relayed
  json="$(docker exec "$1" netbird status --json 2>/dev/null </dev/null)" || { echo "-"; return; }
  direct="$(grep -cE '"connectionType": *"P2P"' <<<"${json//\},/$'\n'}" || true)"
  relayed="$(grep -cE '"connectionType": *"Relayed"' <<<"${json//\},/$'\n'}" || true)"
  if ((relayed)); then echo "$direct direct, $relayed relayed"; else echo "$direct direct"; fi
}

# port_ranges PORT...: sorted ports with runs collapsed, e.g. "51820-51822, 51830".
port_ranges() {
  local p start="" prev="" out=""
  for p in $(printf '%s\n' "$@" | sort -nu) ""; do
    if [[ -n "$p" && -n "$prev" ]] && ((p == prev + 1)); then prev=$p; continue; fi
    if [[ -n "$start" ]]; then
      out+="${out:+, }$start"
      [[ "$prev" == "$start" ]] || out+="-$prev"
    fi
    start=$p prev=$p
  done
  echo "$out"
}

cmd_status() {
  instance_dir "${1:-}" >/dev/null
  compose "$1" exec vpn-exit vpn-exit status
  echo
  compose "$1" exec vpn-exit netbird status
}

cmd_logs() {
  instance_dir "${1:-}" >/dev/null
  compose "$1" logs -f --tail 100
}

cmd_update() {
  local name names dir route
  [[ -z "${1:-}" ]] || instance_dir "$1" >/dev/null
  if [[ -z "${VPN_EXIT_CLI_UPDATED:-}" ]] && update_cli; then
    VPN_EXIT_CLI_UPDATED=1 exec "$CLI_PATH" update ${1:+"$1"}
  fi
  if [[ -n "${1:-}" ]]; then names="$1"; else names="$(instances)"; fi
  [[ -n "$names" ]] || { echo "No exit nodes to update."; return 0; }
  make_work_dir
  fetch_compose "$WORK_DIR/docker-compose.yml"
  for name in $names; do
    log "Updating $name..."
    dir="$BASE_DIR/$name"
    cmp -s "$WORK_DIR/docker-compose.yml" "$dir/docker-compose.yml" ||
      install -m 644 "$WORK_DIR/docker-compose.yml" "$dir/docker-compose.yml"
    compose "$name" pull
    compose "$name" up -d
    if wait_healthy "$name"; then
      route="$(save_route_name "$name")"
      echo "$name is healthy.${route:+ Route name: $(plain "$route")}"
    else
      echo "WARNING: $name is not healthy: sudo $CLI_NAME logs $name" >&2
    fi
  done
  ensure_monitor
}

cmd_remove() {
  local dir answer peer route
  dir="$(instance_dir "${1:-}")"
  peer="$(env_value "$dir" NB_HOSTNAME)"
  route="$(plain "$(cat "$dir/route-name" 2>/dev/null || true)")"
  if tty_available; then
    printf "Stop and delete exit node '%s' (%s)? Type yes: " "$1" "$dir" >/dev/tty
    read -r answer </dev/tty
    [[ "$answer" == yes ]] || die "not removed."
  fi
  local exit_node_id peer_id url cleaned=false
  exit_node_id="$(cat "$dir/exit-node-id" 2>/dev/null || true)"
  peer_id="$(cat "$dir/peer-id" 2>/dev/null || true)"
  url="$(env_value "$dir" NB_MANAGEMENT_URL)"
  compose "$1" down -v
  if [[ -n "$exit_node_id$peer_id" && "$(api_value NB_MANAGEMENT_URL)" == "${url%/}" ]]; then
    API_URL="${url%/}" API_TOKEN="$(api_value NB_API_TOKEN)"
    cleaned=true
    if [[ -n "$exit_node_id" ]] && ! api DELETE "/exit-nodes/$exit_node_id" && [[ "$API_STATUS" != 404 ]]; then
      echo "WARNING: could not delete the exit node${route:+ $route} (HTTP $API_STATUS)." >&2
      cleaned=false
    fi
    if [[ -n "$peer_id" ]] && ! api DELETE "/peers/$peer_id" && [[ "$API_STATUS" != 404 ]]; then
      echo "WARNING: could not delete the peer ${peer:-$1} (HTTP $API_STATUS)." >&2
      cleaned=false
    fi
  fi
  rm -rf "$dir"
  if $cleaned; then
    echo "Removed '$1', its exit node${route:+ ($route)} and its peer ${peer:-$1} in NetBird."
  else
    echo "Removed '$1'. Delete the peer ${peer:-$1} and its exit node${route:+ ($route)} in the NetBird dashboard."
  fi
}

usage() {
  cat <<EOF
$CLI_NAME: NetBird exit nodes that send traffic through a VPN provider
(Proton VPN, Mullvad, IVPN, AirVPN, or any provider with a WireGuard config).

Usage: sudo $CLI_NAME COMMAND [NAME]

Commands:
  add              add an exit node: asks for the provider config, an access token
                   (or a setup key) and names
  list             list the exit nodes on this host
  status NAME      tunnel, routing and NetBird status of an exit node
  logs NAME        follow an exit node's logs
  update [NAME]    update this command, the image and compose file, then restart (all, or NAME)
  remove NAME      stop and delete an exit node
  update-token     replace the saved access token (asks for it, or NB_API_TOKEN=TOKEN)
  monitor          disable unhealthy exit nodes in NetBird, enable them once healthy
                   (runs every minute on its own when a token is saved)
  help             show this help (also -h, --help, or COMMAND -h)

At the config prompt, paste the config (not shown on screen) or enter a file path.

Non-interactive add, for scripts:
  VPN_EXIT_CONFIG=PATH       the provider config, or - to read it from stdin
  NB_API_TOKEN=TOKEN         an admin's access token: creates the setup key and exit node
  NB_SETUP_KEY=KEY           or a setup key from the NetBird dashboard (no exit node created)
  NETBIRD_NON_INTERACTIVE=true
  optional: VPN_EXIT_NAME, NB_MANAGEMENT_URL, NB_HOSTNAME, VPN_EXIT_IMAGE

First install:
  curl -fsSLO https://github.com/$REPO/releases/latest/download/install.sh
  sudo bash install.sh

Docs: https://github.com/$REPO
EOF
}

running_as_cli() {
  local self="${BASH_SOURCE[0]}"
  [[ -f "$self" && -e "$CLI_PATH" && "$(readlink -f "$self")" == "$(readlink -f "$CLI_PATH")" ]]
}

cmd_install() {
  [[ "$(uname -s)" == Linux ]] || die "exit nodes run on Linux."
  [[ $EUID -eq 0 ]] || die "run as root: sudo bash install.sh"
  check_piped_sudo_rs
  ensure_cli
  command -v docker >/dev/null || echo "Note: Docker is required to run exit nodes: https://docs.docker.com/engine/install/"
  cat <<EOF

Next, add an exit node:
  sudo $CLI_NAME add

All commands: $CLI_NAME help
EOF
}

main() {
  local cmd="${1:-}" arg
  for arg in "$@"; do
    case "$arg" in
    -h | --help)
      usage
      return
      ;;
    esac
  done
  if [[ -z "$cmd" ]]; then
    if running_as_cli; then usage; else cmd_install; fi
    return
  fi
  [[ "$cmd" == help ]] && { usage; return; }
  check_host
  case "$cmd" in
  add) cmd_add ;;
  list) cmd_list ;;
  status) cmd_status "${2:-}" ;;
  logs) cmd_logs "${2:-}" ;;
  update) cmd_update "${2:-}" ;;
  remove) cmd_remove "${2:-}" ;;
  update-token) cmd_update_token ;;
  monitor) cmd_monitor ;;
  *) die "unknown command '$cmd'. See: $CLI_NAME help" ;;
  esac
}

main "$@"
