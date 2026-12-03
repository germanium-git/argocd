#!/usr/bin/env bash
# Re-seal telegraf's InfluxDB Cloud write token (SealedSecret telegraf-sealedsecret.yaml →
# telegraf/telegraf-secrets, INFLUXDB_TOKEN) from the Terraform output of
# germanium-git/influxdb-cloud, check InfluxDB accepts it, open the PR, wait for the sync, restart
# telegraf, check it writes without auth errors and post the result to Slack.
#
#   apps/telegraf/renew-secrets.sh
#   INFLUX_REPO=/path/to/influxdb-cloud apps/telegraf/renew-secrets.sh

source "$(dirname "${BASH_SOURCE[0]}")/../../scripts/lib/renew-common.sh"

INFLUX_REPO="${INFLUX_REPO:-$REPO_ROOT/../influxdb-cloud}"
CONF=apps/telegraf/telegraf.conf
INFLUX_URL=$(sed -n 's/^ *urls = \["\([^"]*\)"\].*/\1/p' "$REPO_ROOT/$CONF" | head -1)
INFLUX_ORG=$(sed -n 's/^ *organization = "\([^"]*\)".*/\1/p' "$REPO_ROOT/$CONF" | head -1)
INFLUX_BUCKET=$(sed -n 's/^ *bucket = "\([^"]*\)".*/\1/p' "$REPO_ROOT/$CONF" | head -1)

influx_can_write() { # influx_can_write TOKEN: an empty write (no data) → 204 if the token may write
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
    -H @<(printf 'Authorization: Token %s\n' "$1") --data-binary '' \
    "$INFLUX_URL/api/v2/write?org=$INFLUX_ORG&bucket=$INFLUX_BUCKET&precision=s") || true
  [[ $code == 204 ]] && return 0
  fail "InfluxDB answered HTTP ${code:-none} (204 expected) for bucket $INFLUX_BUCKET."
  return 1
}

telegraf_log_test() { # 90 s of logs from the restarted pod: no auth errors on the InfluxDB output
  local pod since
  read -r pod since < <(kubectl get pods -n telegraf -l app=telegraf --sort-by=.status.startTime \
    -o jsonpath='{.items[-1:].metadata.name} {.items[-1:].status.startTime}') || true
  printf '  %s… watching %s for 90 s (3 write cycles)%s\n' "$DIM" "$pod" "$N"
  sleep 90
  local logs
  logs=$(kubectl logs -n telegraf "$pod" --since-time="$since" 2>/dev/null | grep 'outputs.influxdb_v2' || true)
  if grep -qiE '401|403|unauthori[sz]ed|forbidden|token' <<<"$logs"; then
    fail "telegraf can't write to InfluxDB:"; tail -3 <<<"$logs" | cut -c1-200 | sed 's/^/    /'; return 1
  fi
  if [[ -n $logs ]]; then
    warn "Other output errors (not the token; timeouts happen now and then):"
    tail -2 <<<"$logs" | cut -c1-160 | sed 's/^/    /'
  fi
  ok "No authentication errors from the InfluxDB output in 90 s."
}

renew_influx() {
  help "The write-only 'telegraf' token is influxdb_authorization.writer[\"telegraf\"] in"
  help "germanium-git/influxdb-cloud; its value comes from the Terraform output."
  TOTAL=6
  preflight_cluster
  need terraform
  [[ -d $INFLUX_REPO ]] || die "influxdb-cloud repo not found at $INFLUX_REPO (set INFLUX_REPO=…)."

  step "Rotate the token in Terraform (only if it leaked)"
  help "Just re-sealing (testing the script, new cluster)? Answer n: the current token is reused."
  help "Rotating replaces ${B}influxdb_authorization.writer[\"telegraf\"]${N}${DIM} in InfluxDB Cloud. The old token"
  help "stops working at once, so telegraf can't write until it restarts at the end of this script."
  if confirm "Rotate the telegraf token now?" n; then
    help "Runs in $INFLUX_REPO (state in Terraform Cloud, workspace mygermanium/influxdb-cloud):"
    do_ "${B}terraform apply -replace='influxdb_authorization.writer[\"telegraf\"]'${N}"
    help "Check the plan says '1 to add, 1 to destroy' for writer[\"telegraf\"] only, then type ${B}yes${N}."
    help "Needs 'terraform login' (token for app.terraform.io)."
    (cd "$INFLUX_REPO" && terraform init -input=false >/dev/null && \
      terraform apply -replace='influxdb_authorization.writer["telegraf"]') \
      || die "terraform apply failed or was cancelled; nothing was sealed."
    ok "Token replaced in InfluxDB Cloud."
    help "The repo's daily drift check won't flag it: the new token is in the Terraform state."
  fi

  step "Read the token from the Terraform output and seal it"
  help "Needs 'terraform login' to Terraform Cloud. The token is never printed."
  local tok
  tok=$(cd "$INFLUX_REPO" && terraform output -json writer_tokens | jq -r '.telegraf // empty') \
    || die "terraform output failed in $INFLUX_REPO."
  [[ -n $tok ]] || die "writer_tokens has no 'telegraf' entry."
  influx_can_write "$tok" || die "The token from Terraform can't write to $INFLUX_BUCKET; nothing was sealed."
  ok "InfluxDB accepts the token for bucket $INFLUX_BUCKET (empty test write, no data)."
  seal_into apps/telegraf/telegraf-sealedsecret.yaml telegraf telegraf-secrets INFLUXDB_TOKEN "$tok"
  unset tok
  APPS=(telegraf)
  RESTARTS=("telegraf|telegraf-deployment")

  finish_sealed telegraf "telegraf: renew InfluxDB token"

  step "End-to-end test: telegraf writes with the new token"
  local result="not run"
  if ((SYNCED)); then
    local live
    live=$(kubectl get secret -n telegraf telegraf-secrets -o jsonpath='{.data.INFLUXDB_TOKEN}' | base64 -d)
    if influx_can_write "$live" && telegraf_log_test; then result="passed"; else result="FAILED"; fi
    unset live
  else
    warn "Skipped: the new token isn't live in the cluster yet."
  fi

  step "Verify"
  do_ "Data keeps arriving in bucket ${B}$INFLUX_BUCKET${N} (InfluxDB Cloud → Data Explorer, last 5 min)"
  local icon=":white_check_mark:"; [[ $result == FAILED ]] && icon=":x:"
  slack_notify "$icon telegraf: InfluxDB token re-sealed${PR_URL:+ ($PR_URL)}. Write test after restart: $result."
  pause
  ok "telegraf INFLUXDB_TOKEN renewed."
}

MENU=("influx|InfluxDB Cloud write token|renew_influx")
renew_main "telegraf: renew the InfluxDB token" "$@"
