# Cert Manager

The certification manager instructs the provider Let's Encrypt to issue certificates. The DNS01 challenge is used to prove ownership of the domain operating in CloudFlare.

## Installation
1. Let argo install the helm chart
2. Configure K8s secret holding the CloudFlare token
3. Configure Issuer
4. Try to create a test certificate


### Helm

https://artifacthub.io/packages/helm/cert-manager/cert-manager


### Values.yaml
https://github.com/cert-manager/cert-manager/blob/master/deploy/charts/cert-manager/values.yaml


## Sealed Secret

Create a token in CloudFlare UI with the permission to edit the DNS zone germanium.cz.

```
kubectl create secret generic cloudflare-token-secret -n cert-manager \
    --from-literal=cloudflare-token=xxxx-yyyyyyyyyy-zzzzzzzzzzzz \
    --dry-run=client -o yaml | kubeseal --format=yaml > sealedsecrets-cloudflare.yaml
```

Check the secret
```
kubectl get secret --namespace cert-manager cloudflare-token-secret -o jsonpath="{.data.cloudflare-token}" | base64 -d
```

The secret is used as apiTokenSecretRef in dns01 challenge in the issuer definition and it proves that you own the DNS for your domain name by putting a specific value in a TXT record.

### Renewing the token

Run `apps/cert-manager/renew-secrets.sh` from the repo root in your own terminal. It reads the token
with hidden input, so don't run it via Claude Code's `!`. It needs `kubectl`, `kubeseal` and `gh`
logged in.

It walks you through the Cloudflare dashboard (avatar → User settings → API credentials → API tokens).
You either roll the existing token `certmanager` or create a new one with the same permission
(Zone · DNS · Edit on `germanium.cz`). The script
checks the new token with Cloudflare's `tokens/verify` API and re-seals it into
`addons/sealedsecrets-cloudflare.yaml`, changing only that key. Then it opens a PR, waits until
Argo CD has synced the new value into the cluster and tells you when to delete the old token.
No restart is needed: cert-manager reads the Secret on every challenge.

Before sealing, it checks that the token can see the `germanium.cz` zone and read its DNS records
(read-only). After the sync it offers an end-to-end test: a throwaway Let's Encrypt staging certificate
for `renew-test.germanium.cz` through DNS-01, deleted afterwards. Finally it can post the result to
Slack #alerts-k8s as the argocd bot.

## Issuers

Create two ClusterIssures for having the certificates signed by Let's Encrypt stage and prod.

`cluster-issuer-prod.yaml`
`cluster-issuer-staging.yaml`

## Certificates

`addons/germanium-certificate-prod.yaml` issues the wildcard certificate for *germanium.cz* and **.germanium.cz* (secret `default/germanium-cz-prod-tls`).
The Traefik gateways `traefik-gateway-tls` and `traefik-gateway-tls-tunnel` use it for every HTTPS route, so apps don't need certificates of their own.

`addons/certificate-atlas.yaml` issues the certificate for the UGREEN NAS *atlas.germanium.cz* (secret `default/atlas-tls`).
UGOS can't pull it from the cluster, so after each renewal `atlas/export-atlas-cert.sh --upload` installs it on the NAS over SSH (or exports it for a manual import). See [atlas/RENEWAL.md](atlas/RENEWAL.md).

The staging and `*.local.germanium.cz` certificates, and the per-app certificates, were removed in 2026-11 because nothing used them.
