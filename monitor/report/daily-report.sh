#!/usr/bin/env bash
# Validator status report to Telegram and/or Slack (twice a day by default).
# Installed by setup-monitor.sh as /usr/local/bin/upside-daily-report and run by
# the upside-report.timer. Run by hand any time:  sudo upside-daily-report
#   --dry-run   print the message instead of sending it
set -uo pipefail

DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
for f in /etc/upside-monitor/secrets.env /etc/upside-monitor/report.env; do
  # shellcheck disable=SC1090
  [ -f "$f" ] && . "$f"
done
PROM="${PROM_URL:-http://127.0.0.1:9095}"
UPSIDED="${UPSIDED:-upsided}"
W=cosmos_validator_watcher_

# First value of an instant query, or empty.
q() { curl -fsS --max-time 10 --get --data-urlencode "query=$1" "$PROM/api/v1/query" \
        | jq -r '.data.result[0].value[1] // empty' 2>/dev/null; }
# All results of an instant query, formatted by a jq expression.
qa() { curl -fsS --max-time 10 --get --data-urlencode "query=$1" "$PROM/api/v1/query" \
        | jq -r ".data.result[] | $2" 2>/dev/null; }
# Thousands separators without relying on awk locale support.
commas() { sed -E ':a; s/^([-]?[0-9]+)([0-9]{3})/\1,\2/; ta'; }
num() { awk -v v="${1:-0}" -v d="${2:-0}" 'BEGIN { if (v == "") v = 0; printf "%.*f", d, v }' | commas; }
pct() { if [ -n "${1:-}" ]; then awk -v v="$1" 'BEGIN { printf "%.2f%%", v * 100 }'; else echo "n/a"; fi; }
up()  { awk -v v="${1:-0}" 'BEGIN { printf "%.2f", v / 1e18 }' | commas; }

bonded="$(q "max(${W}is_bonded)")"; jailed="$(q "max(${W}is_jailed)")"
rank="$(q "max(${W}rank)")"; set_size="$(q "max(${W}active_set)")"
tokens="$(q "max(${W}tokens)")"
signed="$(q "sum(increase(${W}validated_blocks[24h])) / (sum(increase(${W}validated_blocks[24h])) + sum(increase(${W}missed_blocks[24h])))")"
missed24="$(q "sum(increase(${W}missed_blocks[24h]))")"
allow="$(q "max(${W}missed_blocks_window / on(chain_id) group_left() (${W}signed_blocks_window * (1 - ${W}min_signed_blocks_per_window)))")"
commission="$(q "sum(${W}commission)")"
net_h="$(q "max(${W}block_height)")"
heights="$(qa 'cometbft_consensus_height' '"\(.metric.role): \(.value[1])"' | sort | paste -sd ',' - | sed 's/,/, /g')"
peers="$(qa 'cometbft_p2p_peers' '"\(.metric.role) \(.value[1])"' | sort | paste -sd ',' - | sed 's/,/, /g')"
disks="$(qa 'max by (role) (1 - node_filesystem_avail_bytes{fstype=~"ext4|xfs|btrfs",mountpoint!~"/boot.*"} / node_filesystem_size_bytes{fstype=~"ext4|xfs|btrfs",mountpoint!~"/boot.*"})' \
          '"\(.metric.role) \((.value[1] | tonumber * 100 | floor))%"' | sort | paste -sd ',' - | sed 's/,/, /g')"
upgrade="$(qa "${W}upgrade_plan" '"\(.metric.version) at height \(.metric.block)"' | head -n1)"
votes="$(qa "${W}vote == 0" '"#\(.metric.proposal_id)"' | sort -u | paste -sd ' ' -)"
reboots="$(qa 'upside_reboot_required == 1' '.metric.role' | sort -u | paste -sd ',' - | sed 's/,/, /g')"
# From the network & earnings exporter (empty if it isn't running)
earn24="$(q 'sum(increase(upside_own_earned_up_total[24h]))')"
earn30="$(q 'sum(increase(upside_own_earned_up_total[30d]))')"
net_active="$(q 'max(upside_validators_bonded)')"; net_jailed="$(q 'max(upside_validators_jailed)')"
net_bt="$(q 'max(upside_chain_block_time_seconds)')"
net_minted="$(q 'max(delta(upside_supply_up[24h]))')"
net_signed="$(q 'sum(increase(upside_validator_signed_blocks_total[24h])) / (sum(increase(upside_validator_signed_blocks_total[24h])) + sum(increase(upside_validator_missed_blocks_total[24h])))')"
alerts="$(qa 'ALERTS{alertstate="firing",severity!="none"}' '"\(.metric.severity): \(.metric.alertname)\(if .metric.role then " (" + .metric.role + ")" else "" end)"' | sort -u)"

# Owner wallet and unclaimed rewards, from the network & earnings exporter
# (the wallet shows from the start; rewards once the validator is registered).
bal_up="$(q 'sum(upside_own_operator_balance_up)')"
comm_w="$(q 'sum(upside_own_commission_waiting_up)')"
self_w="$(q 'sum(upside_own_self_rewards_waiting_up)')"
op=""; wd=""
if [ -n "${VALOPER:-}" ] && command -v "$UPSIDED" >/dev/null 2>&1; then
  op="$("$UPSIDED" debug addr "$VALOPER" 2>/dev/null | awk '/^Bech32 Acc:/ {print $3}')"
  [ -n "$op" ] && [ -n "${REPORT_RPC:-}" ] && \
    wd="$("$UPSIDED" query distribution delegator-withdraw-address "$op" --node "$REPORT_RPC" -o json 2>/dev/null | jq -r '.withdraw_address // empty' 2>/dev/null)"
fi
wallet=""
if [ -n "$bal_up" ]; then
  wallet="👛 <b>Owner wallet</b>: $(num "$bal_up" 2) UP"
  if [ -n "$comm_w$self_w" ]; then
    total_w="$(awk -v a="${comm_w:-0}" -v b="${self_w:-0}" 'BEGIN { printf "%.6f", a + b }')"
    wallet="$wallet
💰 <b>Unclaimed rewards</b>: $(num "$total_w" 2) UP ($(num "${comm_w:-0}" 2) commission + $(num "${self_w:-0}" 2) self-stake)"
  fi
  [ -n "$op" ] && wallet="$wallet
↪️ Claimed rewards go to: <code>${wd:-$op}</code>$([ "${wd:-$op}" = "$op" ] && echo ' (the owner wallet)')"
fi
[ -n "$wallet" ] || wallet="💰 Commission accrued: $(up "${commission:-0}") UP"
[ -n "$earn24" ] && wallet="$wallet
📈 Earned last 24h: <b>$(num "$earn24" 2) UP</b> · last 30 days: $(num "${earn30:-0}" 0) UP"
network=""
[ -n "$net_active" ] && network="
🌐 Network: $(num "$net_active") active validators ($(num "${net_jailed:-0}") jailed) · signing $(pct "$net_signed") · a block every $(num "${net_bt:-0}" 1)s · $(num "${net_minted:-0}" 0) new UP in 24h"

# Headline
if [ "${jailed:-0}" = "1" ]; then head="🔴 JAILED"
elif [ "${bonded:-0}" != "1" ]; then head="🟠 Not in the active set"
elif grep -q '^critical' <<<"$alerts"; then head="🔴 Needs attention"
elif [ -n "$alerts" ] || awk -v s="${signed:-1}" 'BEGIN { exit !(s < 0.99) }'; then head="🟠 Running, with warnings"
else head="🟢 All good"
fi

msg="<b>Upside validator · status report</b>
<i>${VALIDATOR_LABEL:-validator} · $(date -u '+%a %d %b %Y, %H:%M UTC')</i>

<b>${head}</b>

✍️ Signed last 24h: <b>$(pct "$signed")</b> ($(num "${missed24:-0}") missed)
🛡️ Downtime allowance used: $(pct "$allow")
🏅 Rank $(num "${rank:-0}") of $(num "${set_size:-0}") · stake $(num "${tokens:-0}") UP
${wallet}

⛓️ Network height $(num "${net_h:-0}") · nodes: ${heights:-n/a}${network}
🔗 Peers: ${peers:-n/a}
💾 Disk used: ${disks:-n/a}
⬆️ Upgrade scheduled: ${upgrade:-none}
🗳️ Open votes needing you: ${votes:-none}
🔄 Reboot waiting for updates: ${reboots:-none}"
if [ -n "$alerts" ]; then
  msg="$msg

⚠️ <b>Active alerts</b>
$(sed 's/^/• /' <<<"$alerts")"
fi
[ -n "${GRAFANA_URL:-}" ] && msg="$msg

📊 ${GRAFANA_URL}"

if [ "$DRY" = 1 ]; then printf '%s\n' "$msg"; exit 0; fi

sent=0
if [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]; then
  curl -fsS --max-time 20 -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "text=${msg}" \
    -d parse_mode=HTML -d disable_web_page_preview=true >/dev/null && sent=1
fi
if [ -n "${SLACK_WEBHOOK_URL:-}" ]; then
  slack="$(sed -e 's#</\?b>#*#g' -e 's#</\?i>#_#g' -e 's#</\?code>#`#g' <<<"$msg")"
  jq -n --arg t "$slack" '{text: $t}' \
    | curl -fsS --max-time 20 -X POST -H 'Content-type: application/json' --data @- "$SLACK_WEBHOOK_URL" >/dev/null && sent=1
fi
[ "$sent" = 1 ] || { echo "Report not sent: no working Telegram or Slack settings." >&2; exit 1; }
echo "Report sent."
