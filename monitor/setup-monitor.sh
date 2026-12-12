#!/usr/bin/env bash
# Set up monitoring: Prometheus + Alertmanager + Grafana + cosmos-validator-watcher
# in Docker, the network & earnings exporter (systemd), and a daily
# Telegram/Slack report.
#
# Usage:  sudo ./monitor/setup-monitor.sh [--chat <telegram chat id>]
#
# --chat  the Telegram chat for alerts (a group id starts with -). Saves the
#         "/start" step. Every secret can be skipped with Enter: the stack is
#         installed anyway, and re-running later asks again for what is missing.
#
# Two layouts, detected automatically:
#   single server  run it ON THE VALIDATOR (the cheapest setup). Everything is
#                  read from 127.0.0.1 and the validator's address is taken
#                  from its own key file. A free Healthchecks.io check covers
#                  the case where the whole server goes down.
#   separate box   run it on a dedicated monitor machine; set VALIDATOR_TS_IP
#                  (and SENTRY_TS_IP if you have one) in kit.env.
#
# Reads non-secret settings from kit.env (copy kit.env.example and fill it in).
# Asks for secrets interactively and stores them in /etc/upside-monitor/secrets.env
# (root-only). Re-running is safe: it re-renders configs and restarts the stack.
source "$(dirname "$0")/../lib.sh"
require_root
load_env

CHAT_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --chat) CHAT_ARG="${2:-}"; shift 2 || shift ;;
    *) die "Unknown option: $1 (usage: setup-monitor.sh [--chat <telegram chat id>])" ;;
  esac
done
[ -z "$CHAT_ARG" ] || [[ "$CHAT_ARG" =~ ^-?[0-9]+$ ]] || die "--chat must be a Telegram chat id (a number; groups start with -)"

: "${VALIDATOR_LABEL:=my-validator}"
SENTRY_TS_IP="${SENTRY_TS_IP:-}"
VALOPER="${VALOPER:-}"
REPORT_TIME="${REPORT_TIME:-08:00,20:00}"
REPORT_TZ="${REPORT_TZ:-Europe/London}"
MONITOR_TS_IP="$(tailscale_ip)"

if [ "$(cat /etc/upside-role 2>/dev/null)" = "validator" ]; then
  LOCAL=1
  VALIDATOR_ADDR=127.0.0.1
  key="$NODE_HOME/config/priv_validator_key.json"
  [ -f "$key" ] || die "No validator key at $key. Run ./node/init-node.sh validator first."
  # The address of the key this node actually signs with (re-run after importing a key).
  VALIDATOR_HEX="${VALIDATOR_HEX:-$(jq -r .address "$key")}"
  log "Single-server layout: monitoring this validator locally"
else
  LOCAL=0
  : "${VALIDATOR_HEX:?Set VALIDATOR_HEX in kit.env (from ./node/show-validator-pubkey.sh on the validator)}"
  : "${VALIDATOR_TS_IP:?Set VALIDATOR_TS_IP in kit.env (run: tailscale ip -4 on the validator)}"
  [ -n "$MONITOR_TS_IP" ] || die "This machine is not on Tailscale yet. Run ./bootstrap/tailscale-up.sh monitor first."
  VALIDATOR_ADDR="$VALIDATOR_TS_IP"
fi
[[ "$VALIDATOR_HEX" =~ ^[0-9A-Fa-f]{40}$ ]] || die "VALIDATOR_HEX must be 40 hex characters"
VALIDATOR_HEX="$(tr '[:lower:]' '[:upper:]' <<<"$VALIDATOR_HEX")"
ok "Watching validator consensus address $VALIDATOR_HEX"

DEST=/opt/upside-monitor
SECRETS=/etc/upside-monitor/secrets.env

# ------------------------------------------------------------ packages
log "Installing Docker and tools"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y >/dev/null
apt-get install -y --no-install-recommends docker.io docker-compose-v2 gettext-base jq curl python3 >/dev/null
systemctl enable --now docker >/dev/null
[ -x /usr/local/bin/upsided ] || "$KIT_DIR/node/install-upsided.sh" --cli-only
ok "Docker $(docker --version | awk '{print $3}' | tr -d ,) ready"

# ------------------------------------------------------------ secrets
mkdir -p /etc/upside-monitor && chmod 700 /etc/upside-monitor
touch "$SECRETS" && chmod 600 "$SECRETS"
# shellcheck disable=SC1090
. "$SECRETS"
if [ -n "$CHAT_ARG" ] && [ "${TELEGRAM_CHAT_ID:-}" != "$CHAT_ARG" ]; then
  printf 'TELEGRAM_CHAT_ID=%q\n' "$CHAT_ARG" >>"$SECRETS"
  TELEGRAM_CHAT_ID="$CHAT_ARG"
  ok "Telegram chat set: $TELEGRAM_CHAT_ID"
fi

ask_secret() {  # name, prompt
  local name="$1" prompt="$2" val
  if [ -z "${!name:-}" ]; then
    read -r -s -p "$prompt: " val || true; echo
    printf '%s=%q\n' "$name" "$val" >>"$SECRETS"
    printf -v "$name" '%s' "$val"
  fi
}

echo
log "Alert channels (press Enter to skip one)"
ask_secret TELEGRAM_BOT_TOKEN "Telegram bot token from @BotFather"
if [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
  echo "Now open Telegram, find your bot, and send it the message: /start"
  read -r -p "Press Enter once you've sent it... " _
  TELEGRAM_CHAT_ID="$(curl -fsS "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/getUpdates" \
    | jq -r '[.result[] | (.message // .channel_post) | select(.) | .chat.id] | last // empty')"
  [ -n "$TELEGRAM_CHAT_ID" ] || die "Couldn't find your chat. Send /start to the bot and re-run."
  printf 'TELEGRAM_CHAT_ID=%q\n' "$TELEGRAM_CHAT_ID" >>"$SECRETS"
  ok "Telegram chat found: $TELEGRAM_CHAT_ID"
fi
ask_secret SLACK_WEBHOOK_URL "Slack incoming-webhook URL"
ask_secret HEALTHCHECKS_PING_URL "Healthchecks.io ping URL for the dead-man's switch"
if [ -z "${GF_ADMIN_PASSWORD:-}" ]; then
  GF_ADMIN_PASSWORD="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
  printf 'GF_ADMIN_PASSWORD=%q\n' "$GF_ADMIN_PASSWORD" >>"$SECRETS"
fi
NO_CHANNEL=0
if [ -z "${TELEGRAM_BOT_TOKEN:-}${SLACK_WEBHOOK_URL:-}" ]; then
  NO_CHANNEL=1
  warn "No Telegram or Slack yet, so alerts have nowhere to go. Installing everything else; re-run this script to add one."
fi

# ------------------------------------------------------------ files
log "Rendering configuration into $DEST"
mkdir -p "$DEST"
cp -r "$KIT_DIR/monitor/." "$DEST/"
cd "$DEST" || die "cannot enter $DEST"

# The watcher reads our own node plus the public RPC, so it keeps working if one is down.
if [ "$LOCAL" = 1 ]; then OWN_RPC="http://127.0.0.1:26657"
elif [ -n "$SENTRY_TS_IP" ]; then OWN_RPC="http://$SENTRY_TS_IP:26657"
else OWN_RPC="${PUBLIC_RPC_NODE}?__websocket=0"
fi
cat >.env <<EOF
VALIDATOR_HEX=$VALIDATOR_HEX
VALIDATOR_LABEL=$VALIDATOR_LABEL
WATCHER_NODE_1=$OWN_RPC
WATCHER_NODE_2=${PUBLIC_RPC_NODE}?__websocket=0
EOF

umask 077
printf 'GF_SECURITY_ADMIN_PASSWORD=%s\n' "$GF_ADMIN_PASSWORD" >grafana.env
umask 022

# Prometheus scrape targets
{
  cat <<EOF
global:
  scrape_interval: 15s
  evaluation_interval: 15s
  external_labels:
    chain: upside-mainnet

rule_files:
  - /etc/prometheus/rules/*.yml

alerting:
  alertmanagers:
    - static_configs:
        - targets: ["127.0.0.1:9093"]

scrape_configs:
  - job_name: watcher
    static_configs:
      - targets: ["127.0.0.1:8080"]

  - job_name: upside-exporter
    scrape_interval: 30s
    static_configs:
      - targets: ["127.0.0.1:9101"]

  - job_name: cometbft
    static_configs:
      - targets: ["$VALIDATOR_ADDR:26660"]
        labels: {role: validator}
EOF
  [ -n "$SENTRY_TS_IP" ] && cat <<EOF
      - targets: ["$SENTRY_TS_IP:26660"]
        labels: {role: sentry}
EOF
  cat <<EOF

  - job_name: node
    static_configs:
      - targets: ["$VALIDATOR_ADDR:9100"]
        labels: {role: validator}
EOF
  [ "$LOCAL" = 1 ] || cat <<EOF
      - targets: ["$MONITOR_TS_IP:9100"]
        labels: {role: monitor}
EOF
  [ -n "$SENTRY_TS_IP" ] && cat <<EOF
      - targets: ["$SENTRY_TS_IP:9100"]
        labels: {role: sentry}
EOF
  true
} >prometheus/prometheus.yml

# Alertmanager receivers
{
  cat <<'EOF'
global:
  resolve_timeout: 5m

templates:
  - /etc/alertmanager/templates/*.tmpl

route:
  receiver: notify
  group_by: [alertname, role, name]
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 6h
  routes:
    - matchers: [alertname="Watchdog"]
      receiver: deadmans-switch
      group_wait: 0s
      group_interval: 1m
      repeat_interval: 5m
    - matchers: [alertname="StakeIncreased"]
      receiver: notify-once
      group_wait: 0s
      repeat_interval: 720h
    - matchers: [severity="critical"]
      receiver: notify
      repeat_interval: 1h
    - matchers: [severity="info"]
      receiver: notify
      repeat_interval: 24h

inhibit_rules:
  # When a whole machine is down, don't also send every symptom.
  - source_matchers: [alertname="HostDown"]
    target_matchers: [severity=~"warning|info"]
    equal: [role]

receivers:
EOF
  for rcv in notify notify-once; do
    resolved=true; [ "$rcv" = notify-once ] && resolved=false
    echo "  - name: $rcv"
    if [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; then
      cat <<EOF
    telegram_configs:
      - bot_token: '${TELEGRAM_BOT_TOKEN}'
        chat_id: ${TELEGRAM_CHAT_ID}
        parse_mode: HTML
        send_resolved: $resolved
        message: '{{ template "upside.telegram" . }}'
EOF
    fi
    if [ -n "${SLACK_WEBHOOK_URL:-}" ]; then
      cat <<EOF
    slack_configs:
      - api_url: '${SLACK_WEBHOOK_URL}'
        send_resolved: $resolved
        title: '{{ template "upside.slack.title" . }}'
        text: '{{ template "upside.slack.text" . }}'
EOF
    fi
  done
  echo "  - name: deadmans-switch"
  if [ -n "${HEALTHCHECKS_PING_URL:-}" ]; then
    cat <<EOF
    webhook_configs:
      - url: '${HEALTHCHECKS_PING_URL}'
        send_resolved: false
EOF
  fi
} >alertmanager/alertmanager.yml
chown 65534:65534 alertmanager/alertmanager.yml && chmod 600 alertmanager/alertmanager.yml

# Validate before starting
docker run --rm -v "$DEST/prometheus:/etc/prometheus:ro" --entrypoint promtool prom/prometheus:v3.16.0 \
  check config /etc/prometheus/prometheus.yml >/dev/null || die "prometheus.yml failed validation"
docker run --rm -v "$DEST/alertmanager:/etc/alertmanager:ro" --user 65534 --entrypoint amtool prom/alertmanager:v0.35.1 \
  check-config /etc/alertmanager/alertmanager.yml >/dev/null || die "alertmanager.yml failed validation"
ok "Configs validated"

# ------------------------------------------------------------ network & earnings exporter
# Reads the whole network (and your rewards, if VALOPER is set) from our own node,
# falling back to the public RPC while the node is syncing or down.
log "Installing the network & earnings exporter"
install -d /usr/local/lib/upside
install -m 755 "$DEST/exporter/upside-exporter.py" /usr/local/lib/upside/upside-exporter.py
if [ "$LOCAL" = 1 ]; then EXPORTER_RPCS="http://127.0.0.1:26657,$PUBLIC_RPC"
elif [ -n "$SENTRY_TS_IP" ]; then EXPORTER_RPCS="http://$SENTRY_TS_IP:26657,$PUBLIC_RPC"
else EXPORTER_RPCS="$PUBLIC_RPC"
fi
printf 'RPC_URLS=%s\nVALOPER=%s\nLISTEN=127.0.0.1:9101\n' "$EXPORTER_RPCS" "$VALOPER" >/etc/upside-monitor/exporter.env
chmod 644 /etc/upside-monitor/exporter.env
install -m 644 "$DEST/exporter/upside-exporter.service" /etc/systemd/system/upside-exporter.service
systemctl daemon-reload
systemctl enable upside-exporter >/dev/null 2>&1
systemctl restart upside-exporter
[ -n "$VALOPER" ] || warn "VALOPER is empty in kit.env, so the earnings panels stay blank. Add it and re-run."
exporter_ok() { curl -fsS --max-time 3 http://127.0.0.1:9101/metrics 2>/dev/null | grep -q '^upside_exporter_up 1'; }
for _ in $(seq 1 30); do exporter_ok && break; sleep 2; done
if exporter_ok; then
  ok "Exporter reading the chain: $(curl -fsS --max-time 3 http://127.0.0.1:9101/metrics | awk '/^upside_validators_total /{print $2}') validators found"
else
  warn "Exporter not reading the chain yet. Check: journalctl -u upside-exporter -n 50"
fi

# ------------------------------------------------------------ start
log "Starting the monitoring stack"
docker compose pull -q
docker compose up -d --remove-orphans
# Their config files are mounted from here, so a re-run must restart them to load new settings
# (new alert channels, scrape targets, rules); "up -d" leaves running containers alone.
docker compose restart prometheus alertmanager >/dev/null
ok "Stack running: $(docker compose ps --format '{{.Service}}' | tr '\n' ' ')"

# Grafana over Tailscale HTTPS (only devices on your tailnet can reach it)
if [ -n "$MONITOR_TS_IP" ] && timeout 20 tailscale serve --bg --https=443 http://127.0.0.1:3000 >/dev/null 2>&1; then
  GRAFANA_URL="https://$(tailscale status --json | jq -r '.Self.DNSName' | sed 's/\.$//')"
else
  GRAFANA_URL="http://localhost:3000 after: ssh -L 3000:127.0.0.1:3000 root@${MONITOR_TS_IP:-<server-ip>}"
  warn "tailscale serve is off. Turn on MagicDNS and HTTPS Certificates in Tailscale admin > DNS, then re-run this script."
fi

# ------------------------------------------------------------ status report
install -m 755 "$DEST/report/daily-report.sh" /usr/local/bin/upside-daily-report
cat >/etc/upside-monitor/report.env <<EOF
VALOPER=$VALOPER
VALIDATOR_LABEL=$VALIDATOR_LABEL
REPORT_RPC=${OWN_RPC%%\?*}
GRAFANA_URL=$([[ "$GRAFANA_URL" == https://* ]] && echo "$GRAFANA_URL")
EOF
cat >/etc/systemd/system/upside-report.service <<'EOF'
[Unit]
Description=Upside validator status report
After=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/upside-daily-report
EOF
write_report_timer "$REPORT_TIME" "$REPORT_TZ"
ok "Status report scheduled at ${REPORT_TIME//,/ and } ${REPORT_TZ}"

cat <<EOF

------------------------------------------------------------------
 Monitoring is up.
   Grafana  : $GRAFANA_URL
              user: admin   password: in $SECRETS (GF_ADMIN_PASSWORD)
              dashboards: "Upside validator" and "Upside network & earnings"
   Test it  : sudo ./monitor/test-alert.sh      (sends a test alert)
              sudo systemctl start upside-report (sends a status report now)
------------------------------------------------------------------
EOF
if [ "$NO_CHANNEL" = 1 ] || [ -z "${HEALTHCHECKS_PING_URL:-}" ]; then
  warn "Still to add:$([ "$NO_CHANNEL" = 1 ] && echo " Telegram bot token")$([ -z "${HEALTHCHECKS_PING_URL:-}" ] && echo " Healthchecks ping URL"). Re-run: sudo ./monitor/setup-monitor.sh"
fi
