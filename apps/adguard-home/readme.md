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
| Alert | `AdGuardHomeDown` (critical) after 2 minutes without a ready pod (`prometheusrule.yaml`) |

## First setup

1. After the merge, create the Application (no app-of-apps):
   `kubectl apply -f apps/adguard-home/application.yaml`
2. The SRX300 DNS proxy needs the name, like every other app (done on 2026-12-12):
   `set system services dns dns-proxy cache adguard.germanium.cz inet 172.31.1.34`
3. Open <https://adguard.germanium.cz> (the setup wizard) right away: until it is finished, anyone on
   the LAN can complete it and set the admin password. Choose:
   - Admin web interface: **All interfaces** (not `eth0`, that is the pod IP, which changes with every
     restart) and **port 3000** instead of the offered 80. The Service, HTTPRoute and probes use 3000;
     with any other port the pod restarts in a loop.
   - DNS server: All interfaces, port 53. Ignore the "static IP" hint: clients use the MetalLB IP
     `172.31.1.41`, not the pod IP the wizard shows.
   - an admin user and password (store it in Bitwarden)

   At the end the wizard redirects to `http://adguard.germanium.cz:3000`, which times out: open
   <https://adguard.germanium.cz> without a port instead.
4. Settings → DNS → **Server addresses** (the upstream list in the 1.x UI), one per line:
   ```
   https://dns.quad9.net/dns-query
   https://cloudflare-dns.com/dns-query
   [/germanium.cz/]172.31.1.1
   ```
   The last line sends `germanium.cz` to the SRX300 and its static `*.germanium.cz -> 172.31.1.34`
   entries; without it the LAN names resolve to Cloudflare's public addresses. Bootstrap DNS servers
   (plain IPs) can stay at the defaults (`1.1.1.1`, `1.0.0.1`).
5. Filters → DNS blocklists: the default AdGuard DNS filter is enough to start.
6. Test from a LAN machine before touching DHCP:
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

- Image updates (Dependabot) and any change to the pod use the `Recreate` strategy with one replica:
  the LAN has no DNS for the 10–30 s the new pod takes to start. Merge them at a quiet time.
- Chrome may show a red "Dangerous site" page for <https://adguard.germanium.cz>: Safe Browsing
  treats an AdGuard login page on a domain that isn't AdGuard's as phishing. It is a false positive;
  Details → "visit this unsafe site". The allowlist policy `SafeBrowsingAllowlistDomains` only works
  on managed Windows machines.

- The query log and statistics are bbolt databases on NFS. If they ever get corrupted or locked,
  shorten their retention or move `work/` to local storage.
- Upstream docs: <https://github.com/AdguardTeam/AdGuardHome/wiki/Docker>
