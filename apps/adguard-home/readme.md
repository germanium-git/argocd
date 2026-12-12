# AdGuard Home

DNS server with ad and tracker filtering for the LAN. It is a DNS resolver, not a proxy: clients
only need it as their DNS server (handed out by DHCP on the SRX300), nothing is set in browsers.

| | |
|---|---|
| Namespace | `adguard` |
| DNS | `172.31.1.41`, port 53 UDP+TCP (MetalLB `first-pool`, L2), `externalTrafficPolicy: Local` so the query log shows real client IPs |
| Web UI | <https://adguard.germanium.cz>, LAN only (gateway `traefik-gateway-tls`, not the tunnel), port 3000 in the pod |
| Storage | PVC `adguard-home` on `nfs-atlas`, subPaths `conf/` (AdGuardHome.yaml) and `work/` (filters, query log, stats) |
| Image | `adguard/adguardhome`, pinned, updated by Dependabot |
| Replicas | 1 (see [High availability](#high-availability)) |
| DHCP | stays on the SRX300; AdGuard's DHCP server would need hostNetwork and broadcast |

## First setup

1. After the merge, create the Application (no app-of-apps):
   `kubectl apply -f apps/adguard-home/application.yaml`
2. Open <https://adguard.germanium.cz> (the setup wizard) and choose:
   - Admin web interface: all interfaces, **port 3000** (the Service and HTTPRoute point there)
   - DNS server: all interfaces, port 53
   - an admin user and password (store it in Bitwarden)
3. Settings → DNS settings:
   - Upstream DNS servers, e.g. `https://dns.quad9.net/dns-query` and `https://cloudflare-dns.com/dns-query`
   - Keep the LAN names on the SRX300 (its static `*.germanium.cz -> 172.31.1.34` entries):
     `[/germanium.cz/]172.31.1.1`
   - Bootstrap DNS: plain IPs, e.g. `9.9.9.9`, `1.1.1.1`
4. Filters → DNS blocklists: the default AdGuard DNS filter is enough to start.
5. Test from a LAN machine before touching DHCP:
   ```bash
   dig @172.31.1.41 example.com          # resolves
   dig @172.31.1.41 doubleclick.net      # 0.0.0.0 / blocked
   dig @172.31.1.41 grafana.germanium.cz # 172.31.1.34 via the SRX300
   ```

## Switching the LAN to AdGuard (SRX300, done by hand)

- DHCP: hand out `172.31.1.41` as the DNS server.
- Optional, against bypassing: DNAT outbound port 53 (UDP+TCP) from the LAN to `172.31.1.41`, except
  traffic from the cluster nodes/AdGuard itself, and block port 853 (DNS over TLS). DNS over HTTPS in
  browsers and apps with hardcoded resolvers cannot be blocked this way.
- **Do not** give the cluster nodes (172.31.1.50–52) AdGuard as their resolver. CoreDNS forwards to
  the nodes' `/etc/resolv.conf`; if that pointed at AdGuard, a cluster problem would also break the DNS
  that the cluster needs to recover (image pulls etc.).

## High availability

With one replica the LAN has no DNS while the pod restarts or the cluster is down. Options:

- Fallback on the SRX300 / a second DNS server in DHCP: clients use the secondary unpredictably, so
  some queries bypass filtering.
- A second AdGuard instance with its own IP and config sync via
  [adguardhome-sync](https://github.com/bakito/adguardhome-sync): AdGuard Home has no built-in sync.

## Notes

- The query log and statistics are bbolt databases on NFS. If they ever get corrupted or locked,
  shorten their retention or move `work/` to local storage.
- Upstream docs: <https://github.com/AdguardTeam/AdGuardHome/wiki/Docker>
