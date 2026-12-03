#!/usr/bin/env bash
# Renew the Cloudflare API token of external-dns
# (SealedSecret templates/sealedsecrets-cloudflare.yaml → cloudflare/cloudflare-external-dns, env CF_API_TOKEN).
# Walks you through the Cloudflare UI, checks the token can read the zone's DNS, re-seals it, opens
# the PR, waits for the sync, restarts external-dns, checks its first Cloudflare sync in the log
# and posts the result to Slack.
#
#   apps/external-dns/renew-secrets.sh

source "$(dirname "${BASH_SOURCE[0]}")/../../scripts/lib/renew-common.sh"

renew_cloudflare() {
  help "external-dns publishes the CNAMEs for HTTPRoutes in $ZONE."
  TOTAL=7
  preflight_cluster
  need curl
  local bw="Cloudflare API token - external-dns"
  cloudflare_token_steps "external-dns" "Zone · DNS · Edit, Account · Cloudflare Tunnel" "$bw"

  step "Paste the new token"
  local token; read_cloudflare_token token
  seal_into apps/external-dns/templates/sealedsecrets-cloudflare.yaml cloudflare cloudflare-external-dns apiKey "$token"
  unset token
  APPS=(external-dns)
  RESTARTS=("cloudflare|external-dns")

  finish_sealed cf-external-dns "external-dns: renew Cloudflare API token"

  step "End-to-end test: first Cloudflare sync with the new token"
  local result="not run"
  if ((SYNCED)); then
    help "external-dns lists the records of $ZONE in Cloudflare about once a minute. The script"
    help "waits for the first sync after the restart and checks the log for errors. It writes nothing."
    sync_log_test && result="passed" || result="FAILED"
  else
    warn "Skipped: the new token isn't live in the cluster yet (or external-dns wasn't restarted)."
  fi

  step "Verify and clean up"
  do_ "If you created a new token: delete the ${B}old${N} one in the Cloudflare dashboard"
  update_bitwarden "$bw"
  local icon=":white_check_mark:"; [[ $result == FAILED ]] && icon=":x:"
  slack_notify "$icon external-dns: Cloudflare API token re-sealed${PR_URL:+ ($PR_URL)}. First sync after restart: $result."
  pause
  ok "external-dns Cloudflare token renewed."
}

sync_log_test() { # wait up to 3 min for a sync line in the restarted pod's log
  local pod since start=$SECONDS logs
  # newest pod: right after the rollout the old one may still be terminating
  read -r pod since < <(kubectl get pods -n cloudflare -l app.kubernetes.io/name=external-dns \
    --sort-by=.status.startTime -o jsonpath='{.items[-1:].metadata.name} {.items[-1:].status.startTime}') || true
  printf '  %s… waiting for the first sync since %s (up to 3 min)%s\n' "$DIM" "$since" "$N"
  while ((SECONDS - start < 180)); do
    logs=$(kubectl logs -n cloudflare "$pod" --since-time="$since" 2>/dev/null || true)
    if grep -qiE 'level=(error|fatal)|authentication|forbidden|403|invalid.*token' <<<"$logs"; then
      fail "external-dns logs errors:"
      grep -iE 'level=(error|fatal)|authentication|forbidden|403|invalid.*token' <<<"$logs" | tail -5 | cut -c1-200 | sed 's/^/    /'
      return 1
    fi
    if grep -qE 'All records are already up to date|Changing record' <<<"$logs"; then
      ok "external-dns synced with Cloudflare in $((SECONDS - start)) s: $(grep -oE 'All records are already up to date|Changing record' <<<"$logs" | tail -1)."
      return 0
    fi
    sleep 10
  done
  fail "No sync line in 3 min. Check: kubectl logs -n cloudflare $pod --tail=30"
  return 1
}

MENU=("cloudflare|Cloudflare API token|renew_cloudflare")
renew_main "external-dns: renew the Cloudflare API token" "$@"
