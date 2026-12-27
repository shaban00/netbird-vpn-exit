# NetBird VPN Exit

Run a **NetBird exit node whose traffic leaves through a commercial VPN**: Proton VPN, Mullvad, IVPN, AirVPN, or any provider that gives you a WireGuard config file.

Your NetBird clients pick it like any other exit node. Their internet traffic crosses the overlay to the exit node, goes into the provider's tunnel, and reaches the internet from the provider's IP. If the provider tunnel drops, a kill switch blocks the traffic rather than sending it out from your server's own IP.

One container is one exit node. Run several on the same host to offer several locations (`vpn-exit-proton-us`, `vpn-exit-mullvad-se`, ...).

## How it works

```text
NetBird client ──overlay──▶ exit node container ──WireGuard──▶ VPN provider ──▶ internet
                            wt0 (NetBird)      vpn0 (provider)
```

The container runs the official NetBird client plus a second WireGuard interface, `vpn0`, built from your provider's config.

- Traffic that arrives on `wt0` (from your clients) is sent to routing table 51820, which holds only `default dev vpn0` and an `unreachable` fallback.
- An nftables kill switch drops anything from `wt0` that tries to leave by any interface other than `vpn0`. Routing backs it up: if `vpn0` disappears, the table ends in an `unreachable` route instead of falling back to the normal one. Either layer alone stops leaks.
- The rules matching `wt0` sit in prerouting and postrouting, not forward or input. NetBird inserts `iifname wt0 accept` at the top of every other table's forward and input chains, which would skip them.
- Nothing but NetBird peers can use the tunnel. New connections from the provider side, or from the exit node's own network into the overlay, are dropped.
- The exit node's own traffic (NetBird management, signal, relay) uses the host's normal route, so the peer stays online when the provider is down. The provider tunnel's packets carry a firewall mark that keeps them on that route even if NetBird later routes the exit node's own traffic somewhere else.
- A watch loop recreates the provider tunnel and restores the rules if they disappear, and reapplies the config when the handshake goes stale.
- The health check fails when the provider handshake is older than 5 minutes, the internet is not reachable through the tunnel, the routing rules are missing, or NetBird is not connected.

## Quick start

On a Linux host with Docker:

1. Download a WireGuard config from your provider.
2. Create an access token in the NetBird dashboard: **Users → Service Users → Create Service User** with role **Admin** (e.g. `NetBird VPN Exit`), open it, then **Create Access Token**. A service user keeps working when people leave. `add` uses it to create the setup key and the exit node. This needs a NetBird 0.86 or newer server. Without a token, `add` asks for a setup key (reusable, not ephemeral) and you create the exit node yourself.
3. Install the `netbird-vpn-exit` command, then add the exit node:

   ```bash
   curl -fsSLO https://github.com/shaban00/netbird-vpn-exit/releases/latest/download/install.sh
   sudo bash install.sh
   sudo netbird-vpn-exit add
   ```

   `add` asks for the config (a file path, or paste it at the prompt; the pasted config is not shown on screen), your management URL, the access token, and names with sensible defaults. It creates a reusable 30-day setup key, starts the container, waits until it is healthy, and creates an exit node named after where it exits (e.g. `🇬🇧 United Kingdom - England`), with **Auto apply** off.

4. In the NetBird dashboard, **Access Control → Policies → Add Policy**: from the users' groups to the exit node (Destination: the exit node). Without it, nobody can use it.

   Without a token, create it yourself under **Network Routing → Routes → Add Exit Node**: the routing peer is the new peer, distribution groups are who may use it, **Auto apply** off. Then add the policy, with Destination: Peer.

## Managing exit nodes

```bash
sudo netbird-vpn-exit add              # add another exit node (another location or provider)
sudo netbird-vpn-exit list             # exit nodes on this host
sudo netbird-vpn-exit status NAME      # tunnel, routing and NetBird status
sudo netbird-vpn-exit logs NAME        # follow the logs
sudo netbird-vpn-exit update [NAME]    # update the command, image and compose file, restart
sudo netbird-vpn-exit remove NAME      # stop and delete, with its exit node and peer in NetBird
sudo netbird-vpn-exit update-token     # replace the saved access token when it expires
```

With a saved access token, a systemd timer (`netbird-vpn-exit-monitor.timer`) checks every minute. An unhealthy exit node is disabled in NetBird, which removes it from clients' exit node lists, and enabled again after 3 healthy minutes. `list` marks it `(off)` meanwhile. Exit nodes you turn off yourself stay off. 

Each exit node lives in `/opt/netbird-vpn-exit/<name>/` with its `docker-compose.yml`, `.env` and `wg.conf`. Each gets its own UDP port, starting at 51820.

Non-interactive install (`VPN_EXIT_CONFIG=-` reads the config from stdin, e.g. `cat proton-us.conf | sudo VPN_EXIT_CONFIG=- ... netbird-vpn-exit add`):

```bash
sudo VPN_EXIT_CONFIG=./proton-us.conf NB_API_TOKEN=... VPN_EXIT_NAME=proton-us \
  NB_MANAGEMENT_URL=https://netbird.example.com NETBIRD_NON_INTERACTIVE=true netbird-vpn-exit add
```

The container needs `NET_ADMIN`, `NET_RAW` (podman does not grant it by default), `SYS_ADMIN`, `SYS_RESOURCE`, `/dev/net/tun`, and the sysctls in the compose file.

## DNS

The exit node routes traffic, not DNS. Clients keep using the resolver NetBird or their OS gives them:

- A public resolver (1.1.1.1, 9.9.9.9, ...) is reached through the provider tunnel.
- A resolver on the client's local network, such as a home router, is not: NetBird keeps local networks off the exit node, so those lookups go to the router and on to the ISP.

To keep lookups in the tunnel, add a nameserver group in the dashboard (**DNS → Nameservers**) for the same client groups, pointing at the provider's resolver from the `DNS =` line of the config (Proton: `10.2.0.1`). It is reachable only through the exit node.

The exit node itself does not answer DNS for peers: NetBird's resolver there would look names up over the host's normal route, so its DNS ports are closed to the overlay. The `DNS =` line in the provider config is not applied to the exit node.

## Configuration

Set in `.env`:

| Variable                | Default                  | Description                                                              |
| ----------------------- | ------------------------ | ------------------------------------------------------------------------ |
| `NB_SETUP_KEY`          |                          | Setup key, needed for the first start.                                   |
| `NB_MANAGEMENT_URL`     | `https://api.netbird.io` | Your management URL.                                                     |
| `NB_HOSTNAME`           | `vpn-exit`               | Peer name in the dashboard.                                              |
| `NB_HOST_PORT`          | `51820`                  | Host UDP port for direct peer connections. One per exit node on a host.  |
| `VPN_HANDSHAKE_MAX_AGE` | `300`                    | Seconds without a provider handshake before the tunnel counts as down.   |
| `VPN_ALLOW_USERSPACE`   | `true`                   | Use wireguard-go when the host has no WireGuard kernel module.           |
| `VPN_HEALTH_URL`        | `https://1.1.1.1/cdn-cgi/trace` | Fetched through the tunnel by each health check. Empty to skip. |
| `EXIT_IP_CHECK_URL`     | `https://ipinfo.io/json` | Logs the exit IP and location at start (names the route). Empty to skip. |
| `REGION_CHECK_URL`      | `https://ipwho.is/`      | Registry-based location, which wins when it names another country than `EXIT_IP_CHECK_URL` (a server hosted outside the country it is sold as). Also stands in for `EXIT_IP_CHECK_URL` when that refuses, as ipinfo.io often does for shared VPN IPs. Empty to skip. |
| `VPN_EXIT_TABLE`        | `51820`                  | Routing table for client traffic.                                        |
| `VPN_EXIT_RULE_PRIORITY`| `100`                    | Policy rule priority, 2 to 104: before NetBird's own rules (105, 110). The tunnel's mark rule uses this minus one. |
| `VPN_EXIT_FWMARK`       | `0x51820`                | Firewall mark on the provider tunnel's own packets.                      |

The provider config must route everything: `AllowedIPs` has to cover `0.0.0.0/0`. A split config is refused. IPv6 is used when the config has an IPv6 address and `::/0`; otherwise client IPv6 traffic is dropped, not leaked.

`Table`, `PreUp`, `PostUp`, `PreDown`, `PostDown` and `SaveConfig` lines are ignored with a warning.

## Trade-offs

- **Speed.** Traffic takes two WireGuard hops, and the exit node's link carries everything twice. Put it near both your users and the provider server, on a host with good upload (a server, not a home connection).
- **The UDP port.** Opening `NB_HOST_PORT` (51820 for the first exit node) in the cloud firewall lets clients on strict networks (symmetric NAT) connect directly. Most clients connect directly without it, because the exit node sends first and the firewall lets the replies in. A client that can't falls back to a NetBird relay, which in testing cut throughput by about 5x. Check with `netbird status -d` on a client: the exit node should show `Connection type: P2P`. Phones on mobile data may still drop to the relay, since carriers and iOS let idle direct connections lapse.
- **Provider terms.** Some providers limit simultaneous devices or forbid sharing an account. One exit node counts as one device.
- **No port forwarding.** Inbound connections from the provider side are dropped.
- **Exit node only.** The kill switch drops everything else a routing peer would forward, so don't make this peer the routing peer for other networks or resources.
- **No userspace forwarding.** The entrypoint always sets `NB_DISABLE_USERSPACE_ROUTING=true`, whatever `.env` says, so NetBird drops exit traffic rather than forwarding it in userspace past the kill switch. `NB_USE_NETSTACK_MODE` is refused.
- **Who can use it.** Everyone in the exit node policy's source groups sends traffic out under your provider account. Limit the groups, and check your provider's terms on sharing.
- **Provider configs expire.** Some providers rotate keys or servers. When a server goes away, the health check fails; replace `wg.conf` and restart.
- **Disabled means unprotected.** When the monitor disables an exit node, clients that had it selected lose it and their traffic goes out directly, over their own connection, until they pick another one.