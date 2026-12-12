#!/usr/bin/env bash
# Change when the Telegram/Slack status report is sent.
#   Usage:  sudo ./monitor/set-report-times.sh 10:00,22:00 Asia/Bangkok
# Times are HH:MM, comma-separated; the timezone is any name from
# `timedatectl list-timezones`. Saved in kit.env so setup-monitor.sh keeps it.
source "$(dirname "$0")/../lib.sh"
require_root

TIMES="${1:-}"; TZONE="${2:-}"
[[ "$TIMES" =~ ^([01][0-9]|2[0-3]):[0-5][0-9](,([01][0-9]|2[0-3]):[0-5][0-9])*$ ]] \
  || die "Times must look like 10:00 or 10:00,22:00"
[ -n "$TZONE" ] && [ -f "/usr/share/zoneinfo/$TZONE" ] || die "Unknown timezone '$TZONE' (e.g. Asia/Bangkok, Europe/London)"

f="$KIT_DIR/kit.env"
[ -f "$f" ] || cp "$KIT_DIR/kit.env.example" "$f"
for kv in "REPORT_TIME=$TIMES" "REPORT_TZ=$TZONE"; do
  k="${kv%%=*}"
  if grep -q "^$k=" "$f"; then sed -i "s|^$k=.*|$kv|" "$f"; else echo "$kv" >>"$f"; fi
done

write_report_timer "$TIMES" "$TZONE"
[ -f "$KIT_DIR/monitor/report/daily-report.sh" ] && install -m 755 "$KIT_DIR/monitor/report/daily-report.sh" /usr/local/bin/upside-daily-report
ok "Status report: ${TIMES//,/ and } ($TZONE)"
systemctl list-timers upside-report.timer --no-pager | sed -n '1,2p'
