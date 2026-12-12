#!/usr/bin/env bash
# One-screen health check of the monitoring stack. Prints no secrets.
# Usage:  sudo ./monitor/check-monitor.sh
source "$(dirname "$0")/../lib.sh"
require_root
set +e +o pipefail   # a read-only check: keep going past anything that fails

SECRETS=/etc/upside-monitor/secrets.env
# shellcheck disable=SC1090
[ -f "$SECRETS" ] && . "$SECRETS"
PROM=http://127.0.0.1:9095   # 9090 is the node gRPC
get() { curl -fsS --max-time 5 "$1" 2>/dev/null || true; }
yn() { if [ -n "$1" ]; then echo yes; else echo "NO (re-run setup-monitor.sh)"; fi; }

log "Services"
for s in "$SERVICE_NAME" upside-exporter docker upside-report.timer upside-autostage.timer; do
  printf '  %-24s %s\n' "$s" "$(systemctl is-active "$s" 2>/dev/null || true)"
done

log "Containers"
docker ps -a --format '{{.Names}} {{.State}} {{.Status}}' 2>/dev/null \
  | sed 's/^upside-monitor-//; s/-1 / /' | awk '{printf "  %-24s %s\n", $1, substr($0, index($0,$2))}'

log "Prometheus targets"
t="$(get "$PROM/api/v1/targets")"
if [ -n "$t" ]; then
  jq -r '.data.activeTargets[] | "  \(.labels.job) \(.labels.instance // "")|\(.health)|\(.lastError // "" | .[0:30])"' <<<"$t" \
    | awk -F'|' '{printf "%-34s %-5s %s\n", $1, $2, $3}'
else
  echo "  Prometheus not answering"
fi

log "Alerts firing now"
a="$(get "$PROM/api/v1/alerts")"
if [ -n "$a" ]; then
  out="$(jq -r '.data.alerts[] | select(.state=="firing") | "  \(.labels.alertname) (\(.labels.severity // "-"))"' <<<"$a")"
  [ -n "$out" ] && echo "$out" || echo "  none"
  pend="$(jq -r '[.data.alerts[] | select(.state=="pending") | .labels.alertname] | join(", ")' <<<"$a")"
  [ -z "$pend" ] || echo "  pending: $pend"
else
  echo "  Prometheus not answering"
fi

log "Network & earnings exporter"
m="$(get http://127.0.0.1:9101/metrics)"
if [ -n "$m" ]; then
  awk '
    /^upside_chain_height /            {printf "  chain height       %s\n", $2}
    /^upside_validators_total /        {printf "  validators         %s", $2}
    /^upside_validators_bonded /       {printf "  (%s active", $2}
    /^upside_validators_jailed /       {printf ", %s jailed)\n", $2}
    /^upside_staking_bonded_up /       {printf "  staked             %.0f UP\n", $2}
    /^upside_own_operator_balance_up / {printf "  your wallet        %.2f UP\n", $2}
    /^upside_own_commission_waiting_up / {printf "  commission waiting %.4f UP\n", $2}
  ' <<<"$m"
else
  echo "  exporter not answering (journalctl -u upside-exporter -n 50)"
fi

log "Grafana"
echo "  health             $(get http://127.0.0.1:3000/api/health | jq -r '.database // "not answering"' 2>/dev/null)"
url="$(grep -s '^GRAFANA_URL=' /etc/upside-monitor/report.env | cut -d= -f2- || true)"
echo "  address            ${url:-not on Tailscale HTTPS yet}"

log "Alert channels (values not shown)"
echo "  Telegram chat      $(yn "${TELEGRAM_CHAT_ID:-}")"
echo "  Telegram token     $(yn "${TELEGRAM_BOT_TOKEN:-}")"
echo "  Slack webhook      $([ -n "${SLACK_WEBHOOK_URL:-}" ] && echo yes || echo "not used")"
echo "  Healthchecks URL   $(yn "${HEALTHCHECKS_PING_URL:-}")"

log "Server"
df -h / | awk 'NR==2 {print "  disk               " $5 " used, " $4 " free"}'
echo "  reboot needed      $([ -f /var/run/reboot-required ] && echo yes || echo no)"
exit 0
