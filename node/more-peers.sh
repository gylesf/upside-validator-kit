#!/usr/bin/env bash
# Give a single-server validator more peers, so one peer going down can't cut
# it off from the chain. Turns on peer exchange with the Foundation seed and
# keeps the Foundation sentries as persistent peers. Outbound only: the
# firewall keeps 26656 closed and no external address is advertised.
#
# Usage:  sudo ./node/more-peers.sh          turn it on
#         sudo ./node/more-peers.sh --off    back to the Foundation sentries only
#
# Restarts the node (a few seconds; well inside the downtime allowance).
source "$(dirname "$0")/../lib.sh"
require_root
load_env

case "${1:-}" in
  "")
    cfg_set config p2p.pex true
    cfg_set config p2p.seeds "$SEEDS"
    cfg_set config p2p.external_address ""
    ok "Peer exchange on (outbound only), seed added"
    want=3 ;;
  --off)
    cfg_set config p2p.pex false
    cfg_set config p2p.seeds ""
    ok "Peer exchange off: Foundation sentries only"
    want=1 ;;
  *) die "Usage: $0 [--off]" ;;
esac

if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^26656'; then
  warn "The firewall has 26656 open. A validator should keep it closed: sudo ./bootstrap/firewall.sh validator"
fi

systemctl restart "$SERVICE_NAME"
log "Restarted. Counting peers for up to 3 minutes..."
n=0
for _ in $(seq 1 18); do
  sleep 10
  n="$(curl -fsS --max-time 5 http://127.0.0.1:26657/net_info 2>/dev/null | jq -r '.result.n_peers // 0' 2>/dev/null || echo 0)"
  echo "  peers: $n"
  [ "${n:-0}" -ge "$want" ] && break
done
if [ "${n:-0}" -ge "$want" ]; then
  ok "$n peers connected"
else
  warn "Only $n peer(s) so far. It can take a few more minutes; check with: sudo ./node/status.sh"
fi
