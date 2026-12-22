# Home Assistant

## Helm Chart

https://github.com/pajikos/home-assistant-helm-chart

https://artifacthub.io/packages/helm/helm-hass/home-assistant/


All values
https://github.com/pajikos/home-assistant-helm-chart/blob/main/charts/home-assistant/values.yaml

## Networking

Traffic reaches this app through the Cloudflare Tunnel (`cloudflared`, namespace
`cloudflare`), not the MetalLB IP directly — its config forwards all
`*.germanium.cz` hostnames to Traefik's `websecure` entrypoint regardless of
host, and DNS for `homeassist.germanium.cz` is a CNAME to the tunnel
(`f14686c6-...cfargotunnel.com`), not `172.31.1.34`.

Routing uses Gateway API via the chart's native `httpRoute` support
(`home-assistant.httpRoute` in `values.yaml`) instead of an Ingress. The
HTTPRoute attaches to `traefik/traefik-gateway-tls-tunnel`
(`apps/traefik/addons/gateway-tls-tunnel.yaml`) rather than the regular
`traefik-gateway-tls` — external-dns only reads its `target` override
annotation from the Gateway object, never from HTTPRoute, so tunnel-routed
apps need a Gateway carrying that tunnel target, separate from the one
direct-IP apps (e.g. esphome) use. `traefik-gateway-tls-tunnel` is shared and
also intended for other Cloudflare-tunneled apps (n8n, paperless) when they
migrate off Ingress.

No HTTP (port 80) redirect route is needed: `cloudflared` only forwards to
Traefik's HTTPS entrypoint, and Cloudflare's edge already handles the
http→https upgrade before traffic reaches the tunnel.

The chart's own `ingress` is disabled (`home-assistant.ingress.enabled: false`).

## Upgrades

The chart repository is `https://blog.pavelsklenar.com/home-assistant-helm-chart/`
(the documented `pajikos.github.io` URL only redirects there over plain HTTP).
It is declared under `registries` in `.github/dependabot.yml`; without that
entry the Dependabot proxy blocks the host and chart updates are never proposed.

Since HA 2026.8 the `http:` settings live in `/config/.storage/http` (editable
in the UI) instead of `configuration.yaml`. The first start on 2026.8+ imports
the YAML block once and restores the trusted proxy masks that releases up to
2026.7.1 lost in storage. After that HA ignores the YAML block and raises a
repair issue while it is still present (it stops working in 2027.2), so delete
it from `/config/configuration.yaml`. The chart's init script merges its
template into the existing file and never removes keys.

## Planned

- **Camera dashboard** for Frigate (`camera.brana`, `camera.vchod`, from the
  Frigate integration): either `picture-entity` cards with `camera_view: live`,
  or the Advanced Camera Card (formerly Frigate card) from the Marketplace
  (Settings > Marketplace, the built-in successor of HACS since 2026.11).
- Remove the `configuration.yaml.<timestamp>` copies the chart's init script
  leaves in `/config` on every start.
