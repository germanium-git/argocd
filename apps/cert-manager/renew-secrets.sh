#!/usr/bin/env bash
# Renew the Cloudflare API token cert-manager uses for DNS-01 challenges
# (SealedSecret addons/sealedsecrets-cloudflare.yaml → cert-manager/cloudflare-token-secret).
# Walks you through the Cloudflare UI, checks the token can read the zone's DNS, re-seals it, opens
# the PR, waits for the sync, issues a throwaway staging certificate and posts the result to Slack.
#
#   apps/cert-manager/renew-secrets.sh

source "$(dirname "${BASH_SOURCE[0]}")/../../scripts/lib/renew-common.sh"

renew_cloudflare() {
  help "cert-manager writes _acme-challenge TXT records in $ZONE to get Let's Encrypt"
  help "certificates. A dead token shows up only at the next renewal, as failing challenges."
  TOTAL=6
  preflight_cluster
  need curl
  local bw="Cloudflare API token - certmanager"
  cloudflare_token_steps "certmanager" "Zone · DNS · Edit" "$bw"

  step "Paste the new token"
  local token; read_cloudflare_token token
  seal_into apps/cert-manager/addons/sealedsecrets-cloudflare.yaml cert-manager cloudflare-token-secret cloudflare-token "$token"
  unset token
  APPS=(cert-manager)

  finish_sealed cf-cert-manager "cert-manager: renew Cloudflare API token"

  step "End-to-end test: issue a staging certificate"
  local result="not run"
  if ((SYNCED)); then
    help "Requests a throwaway Let's Encrypt ${B}staging${N}${DIM} certificate for renew-test.$ZONE through"
    help "DNS-01 with the new token (cert-manager adds and removes an _acme-challenge TXT record),"
    help "then deletes it. Staging certificates aren't trusted and don't count against prod limits."
    if confirm "Run the test (takes 1–3 min)?"; then
      staging_cert_test && result="passed" || result="FAILED"
    fi
  else
    warn "Skipped: the new token isn't live in the cluster yet, so the test would check the old one."
  fi

  step "Verify and clean up"
  help "cert-manager reads the Secret on every challenge; no restart needed."
  kubectl get certificates -A
  do_ "All certificates above should be Ready=True"
  do_ "If you created a new token: delete the ${B}old${N} one in the Cloudflare dashboard"
  update_bitwarden "$bw"
  local icon=":white_check_mark:"; [[ $result == FAILED ]] && icon=":x:"
  slack_notify "$icon cert-manager: Cloudflare API token re-sealed${PR_URL:+ ($PR_URL)}. Staging certificate test: $result."
  pause
  ok "cert-manager Cloudflare token renewed."
}

staging_cert_test() { # issue + delete a staging certificate via DNS-01
  local ns=cert-manager name=renew-test start=$SECONDS rc=0
  kubectl apply -f - >/dev/null <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: $name
  namespace: $ns
spec:
  secretName: $name-staging-tls
  dnsNames: [renew-test.$ZONE]
  issuerRef: {kind: ClusterIssuer, name: letsencrypt-staging}
  privateKey: {rotationPolicy: Always}
YAML
  printf '  %s… waiting for the certificate (up to 5 min)%s\n' "$DIM" "$N"
  if kubectl wait -n "$ns" "certificate/$name" --for=condition=Ready --timeout=300s >/dev/null 2>&1; then
    ok "Staging certificate issued in $((SECONDS - start)) s: DNS-01 works with the new token."
  else
    rc=1
    fail "No certificate after 5 min. Details:"
    kubectl get certificaterequests,orders,challenges -n "$ns" 2>/dev/null | sed 's/^/    /'
    help "Look at: kubectl describe challenges -n $ns   (Cloudflare errors show there)"
    confirm "Keep the test objects for debugging?" n && return $rc
  fi
  kubectl delete -n "$ns" "certificate/$name" --ignore-not-found >/dev/null
  kubectl delete -n "$ns" "secret/$name-staging-tls" --ignore-not-found >/dev/null
  ok "Test certificate removed."
  return $rc
}

MENU=("cloudflare|Cloudflare API token (DNS-01)|renew_cloudflare")
renew_main "cert-manager: renew the Cloudflare API token" "$@"
