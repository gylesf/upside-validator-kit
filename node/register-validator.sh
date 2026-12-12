#!/usr/bin/env bash
# Register this node as a validator (create-validator), signed with the
# operator wallet's recovery phrase.
#
#   sudo ./node/register-validator.sh --check [rate]   no phrase needed: shows the chain's
#                                                       rules and simulates the transaction
#   sudo ./node/register-validator.sh <rate>            register for real
#
# <rate> is the commission as a fraction: 0.10 = 10%, 1 = 100%.
#
# The phrase is read without showing it, the key exists only in a RAM folder
# for the length of the run and is wiped at the end (also on error or Ctrl-C).
# Nothing is sent until you type "yes".
#
# From kit.env: VALOPER (your upvaloper1... address), VALIDATOR_LABEL (public name).
# Optional:  STAKE_UP   UP to self-stake (default: whole wallet minus KEEP_UP)
#            KEEP_UP    UP left in the wallet for fees (default 100)
#            MAX_RATE   highest commission ever allowed; can't be raised later (default 1)
#            MAX_CHANGE most the rate can move in one day (default 0.05)
#            DETAILS, WEBSITE, IDENTITY, SECURITY_CONTACT  public description fields
source "$(dirname "$0")/../lib.sh"
require_root
load_env

MODE=real; RATE=""
case "${1:-}" in
  --check) MODE=check; RATE="${2:-0.10}" ;;
  ""|-h|--help) sed -n '2,21p' "$0"; exit 0 ;;
  *) RATE="$1" ;;
esac
dec_ok() { [[ "$1" =~ ^(0(\.[0-9]{1,18})?|1(\.0{1,18})?|\.[0-9]{1,18})$ ]]; }
dec_ok "$RATE" || die "Commission must be a fraction between 0 and 1, e.g. 0.10 for 10%"
MAX_RATE="${MAX_RATE:-1}"; MAX_CHANGE="${MAX_CHANGE:-0.05}"; KEEP_UP="${KEEP_UP:-100}"
if ! dec_ok "$MAX_RATE" || ! dec_ok "$MAX_CHANGE"; then die "MAX_RATE and MAX_CHANGE must be fractions between 0 and 1"; fi
: "${VALOPER:?Set VALOPER in kit.env: ./set-validator.sh upvaloper1... name}"
case "${VALIDATOR_LABEL:-}" in ""|my-validator) die "Set VALIDATOR_LABEL in kit.env (the public name)";; esac

bin="$(upsided_bin)"
RPC="tcp://127.0.0.1:26657"
T="$(mktemp -d /dev/shm/upside-reg.XXXXXX)"; chmod 700 "$T"
trap 'rm -rf "$T"' EXIT
trap 'echo; rm -rf "$T"; exit 130' INT TERM
C=(--home "$T" --node "$RPC")                       # client flags: nothing touches the node's home
K=(--keyring-backend test --keyring-dir "$T")
q() { "$bin" query "$@" "${C[@]}" --output json; }
py() { python3 -c "$1" "${@:2}"; }                   # big-number arithmetic
errs() { grep -v -E '^[[:space:]]+-|^(Usage|Flags|Global Flags|Examples|Where)|^[[:space:]]*$|^  upsided|^[{}]|^[[:space:]]+"|^\$ |^where ' <<<"$1" | head -4 >&2; }

# ------------------------------------------------------------ node and chain
st="$(curl -fsS --max-time 5 http://127.0.0.1:26657/status)" || die "This node's RPC isn't answering. Is it running? sudo ./node/status.sh"
[ "$(jq -r .result.sync_info.catching_up <<<"$st")" = "false" ] || die "The node is still catching up. Wait until ./node/status.sh says catching up: false"
[ "$(jq -r .result.node_info.network <<<"$st")" = "$CHAIN_ID" ] || die "Node is on another chain"
PUBKEY="$(as_node "$bin" comet show-validator --home "$NODE_HOME")"
CONS_HEX="$(jq -r .result.validator_info.address <<<"$st")"

ACC="$("$bin" debug addr "$VALOPER" 2>/dev/null | awk '/^Bech32 Acc:/ {print $3}' || true)"
[[ "$ACC" == up1* ]] || die "VALOPER in kit.env doesn't look like an upvaloper1... address"
if q staking validator "$VALOPER" >/dev/null 2>&1; then
  die "$VALOPER is already registered. Nothing to do: check it with ./monitor/check-monitor.sh"
fi

params="$(q staking params)" || die "Couldn't read staking settings from this node"
DENOM="$(jq -r '.params.bond_denom' <<<"$params")"
[ "$DENOM" = "aup" ] || die "Unexpected bond denom '$DENOM'"
MIN_RATE="$(jq -r '.params.min_commission_rate // "0"' <<<"$params")"
# Decimals come back either as "0.05" or as raw 18-decimal integers ("50000000000000000").
MIN_RATE="$(py 'import sys; from decimal import Decimal as D; v=sys.argv[1]; print(D(v) if "." in v else D(v)/D(10)**18)' "$MIN_RATE")"
MAX_VALS="$(jq -r '.params.max_validators' <<<"$params")"
vals="$(q staking validators --page-limit 500)" || die "Couldn't read the validator list from this node"
BONDED="$(jq '[.validators[] | select(.status=="BOND_STATUS_BONDED")] | length' <<<"$vals")"
LOWEST="$(jq -r '[.validators[] | select(.status=="BOND_STATUS_BONDED") | .tokens] | min_by(length, .) // "0"' <<<"$vals")"

BAL="$(q bank balance "$ACC" aup | jq -r '.balance.amount // "0"' || echo 0)"
if [ -n "${STAKE_UP:-}" ]; then
  [[ "$STAKE_UP" =~ ^[0-9]+$ ]] || die "STAKE_UP must be a whole number of UP"
  STAKE="$(py 'import sys; print(int(sys.argv[1]) * 10**18)' "$STAKE_UP")"
else
  STAKE="$(py 'import sys; b,k=int(sys.argv[1]),int(sys.argv[2]); s=(b - k*10**18)//10**18*10**18; print(max(s,0))' "$BAL" "$KEEP_UP")"
fi
py 'import sys; s,b,k=map(int,sys.argv[1:4]); sys.exit(0 if 0 < s and s + k*10**18 <= b else 1)' "$STAKE" "$BAL" "$KEEP_UP" \
  || die "Wallet $ACC holds $(py 'import sys; print(int(sys.argv[1])/1e18)' "$BAL") UP: not enough to stake $(py 'import sys; print(int(sys.argv[1])//10**18)' "$STAKE") UP and keep $KEEP_UP UP for fees"
py 'import sys; from decimal import Decimal as D; r,mx,mn=map(D,sys.argv[1:4]); sys.exit(0 if mn <= r <= mx else 1)' "$RATE" "$MAX_RATE" "$MIN_RATE" \
  || die "Commission $RATE must be between the chain minimum ($MIN_RATE) and MAX_RATE ($MAX_RATE)"
ENTERS="$(py 'import sys; s,l,b,m=int(sys.argv[1]),int(sys.argv[2]),int(sys.argv[3]),int(sys.argv[4]); print("yes" if b < m or s > l else "NO: the active set is full and your stake is below the lowest")' "$STAKE" "$LOWEST" "$BONDED" "$MAX_VALS")"

# ------------------------------------------------------------ transaction
J="$T/validator.json"
jq -n --argjson pk "$PUBKEY" --arg amt "${STAKE}aup" --arg m "$VALIDATOR_LABEL" \
  --arg id "${IDENTITY:-}" --arg web "${WEBSITE:-}" --arg sec "${SECURITY_CONTACT:-}" --arg det "${DETAILS:-}" \
  --arg r "$RATE" --arg mr "$MAX_RATE" --arg mc "$MAX_CHANGE" \
  '{pubkey:$pk, amount:$amt, moniker:$m, identity:$id, website:$web, security:$sec, details:$det,
    "commission-rate":$r, "commission-max-rate":$mr, "commission-max-change-rate":$mc, "min-self-delegation":"1"}' >"$J"

BASE="$(q feemarket base-fee 2>/dev/null | jq -r '.base_fee // "0"' || echo 0)"
MINGP="$(q feemarket params 2>/dev/null | jq -r '.params.min_gas_price // "0"' || echo 0)"
# Upside transactions in practice pay 10000 aup per gas; never go below that.
GP="$(py 'import sys,math; from decimal import Decimal as D; f=lambda v: D(v) if "." in v else D(v); v=max(f(sys.argv[1]),f(sys.argv[2])); print(max(int(sys.argv[3]), math.ceil(v*D("1.5"))))' "$BASE" "$MINGP" "${GAS_PRICE_FLOOR:-10000}")"
TX=(tx staking create-validator "$J" --chain-id "$CHAIN_ID" "${C[@]}" --gas-prices "${GP}aup")

# Simulate on this node with no key: build the unsigned transaction, then ask the
# node what it would do with it (cosmos.tx.v1beta1.Service/Simulate).
SEQ="$(q auth account "$ACC" 2>/dev/null | jq -r '[.. | objects | select(has("sequence")) | .sequence][0] // "0"' || echo 0)"
"$bin" tx staking create-validator "$J" --home "$T" --from "$ACC" --gas-prices "${GP}aup" --gas 2000000 \
  --generate-only --offline -a 0 -s "$SEQ" >"$T/unsigned.json" 2>"$T/err" || { errs "$(cat "$T/err")"; die "Couldn't build the transaction"; }
jq --arg seq "$SEQ" '.auth_info.signer_infos=[{"public_key":null,"mode_info":{"single":{"mode":"SIGN_MODE_DIRECT"}},"sequence":$seq}] | .signatures=[""]' \
  "$T/unsigned.json" >"$T/sim.json"
TXB64="$("$bin" tx encode "$T/sim.json" --home "$T" 2>"$T/err")" || { errs "$(cat "$T/err")"; die "Couldn't encode the transaction"; }
EST="$(python3 - "$TXB64" 2>"$T/err" <<'PYSIM'
import base64, json, sys, urllib.request
tx = base64.b64decode(sys.argv[1])
def varint(n):
    out = b""
    while True:
        b, n = n & 0x7F, n >> 7
        if n: out += bytes([b | 0x80])
        else: return out + bytes([b])
def rd(b, i):
    n = s = 0
    while True:
        c = b[i]; i += 1; n |= (c & 0x7F) << s; s += 7
        if c < 0x80: return n, i
req = b"\x12" + varint(len(tx)) + tx          # SimulateRequest.tx_bytes = 2
url = ("http://127.0.0.1:26657/abci_query?path=%22/cosmos.tx.v1beta1.Service/Simulate%22&data=0x" + req.hex())
r = json.load(urllib.request.urlopen(url, timeout=30))["result"]["response"]
if int(r.get("code", 0)) != 0:
    sys.exit(r.get("log") or json.dumps(r))
v, i, gas = base64.b64decode(r.get("value") or ""), 0, 0
while i < len(v):                               # SimulateResponse.gas_info = 1 {gas_used = 2}
    key, i = rd(v, i)
    if key & 7 == 2:
        ln, i = rd(v, i); sub = v[i:i + ln]; i += ln
        if key >> 3 == 1:
            j = 0
            while j < len(sub):
                k, j = rd(sub, j); n, j = rd(sub, j)
                if k >> 3 == 2: gas = n
    elif key & 7 == 0: _, i = rd(v, i)
    else: break
print(gas)
PYSIM
)" || { errs "$(cat "$T/err")"; die "The chain would reject this transaction (see above)"; }
[[ "$EST" =~ ^[1-9][0-9]*$ ]] || die "Couldn't read the gas estimate"
GAS=$(( EST * 14 / 10 ))
FEE_UP="$(py 'import sys; from decimal import Decimal as D; print(f"{D(int(sys.argv[1])*int(sys.argv[2]))/D(10)**18:.12f}".rstrip("0"))' "$GAS" "$GP")"

up() { py 'import sys; print(f"{int(sys.argv[1])/1e18:,.2f}")' "$1"; }
pct() { py 'import sys; from decimal import Decimal as D; print(f"{(D(sys.argv[1])*100).normalize():f}%")' "$1"; }
echo
echo "  name               $VALIDATOR_LABEL"
echo "  operator wallet    $ACC"
echo "  validator address  $VALOPER"
echo "  signing key (hex)  $CONS_HEX   (this server's)"
echo "  wallet balance     $(up "$BAL") UP"
echo "  self-stake         $(up "$STAKE") UP"
echo "  commission         $(pct "$RATE") now, never above $(pct "$MAX_RATE"), moves at most $(pct "$MAX_CHANGE") a day"
echo "  network fee        about $FEE_UP UP (gas $GAS at $GP aup)"
echo "  active set         $BONDED of $MAX_VALS used; lowest active stake $(up "$LOWEST") UP; you'd be active: $ENTERS"
echo "  simulation         OK, the chain accepts it"
echo

if [ "$MODE" = check ]; then
  log "Other validators' commission (now / max / max change a day)"
  jq -r 'def dec: if test("[.]") then tonumber else tonumber/1e18 end; def p: (dec*10000|round/100|tostring)+"%";
    .validators | sort_by(.tokens | length, .) | reverse | .[] |
    "  \(.description.moniker[0:18] | . + (" " * (19 - length)))\(.commission.commission_rates | "\(.rate|p) / \(.max_rate|p) / \(.max_change_rate|p)")\(if .jailed then "  jailed" else "" end)"' <<<"$vals"
  echo
  ok "Check only: nothing signed or sent. To register:  sudo ./node/register-validator.sh <rate>"
  exit 0
fi

# ------------------------------------------------------------ sign and send
echo "Paste the 12 or 24-word recovery phrase for $ACC and press Enter."
read -r -s -p "(nothing will show while you paste) " MN; echo
words=$(wc -w <<<"$MN")
case "$words" in 12|15|18|21|24) ;; *) MN=""; die "That was $words words; a recovery phrase has 12 or 24.";; esac
printf '%s' "$MN" | "$bin" keys add op --recover "${K[@]}" --home "$T" --output json >/dev/null 2>"$T/err" \
  || { MN=""; die "That phrase wasn't accepted: $(tail -1 "$T/err")"; }
MN=""
GOT="$("$bin" keys show op -a "${K[@]}" --home "$T")"
[ "$GOT" = "$ACC" ] || die "That phrase opens $GOT, not $ACC. Nothing was sent; the key has been wiped."
ok "Phrase matches $ACC"

read -r -p "Type yes to register $VALIDATOR_LABEL with $(up "$STAKE") UP at $(pct "$RATE") commission: " ans
[ "$ans" = "yes" ] || die "Cancelled. Nothing was sent; the key has been wiped."

res="$("$bin" "${TX[@]}" --from op "${K[@]}" --gas "$GAS" -y --output json 2>"$T/err")" || true
rm -rf "$T/keyring-test"                            # done with the key
code="$(jq -r '.code // empty' <<<"$res" 2>/dev/null)"
HASH="$(jq -r '.txhash // empty' <<<"$res" 2>/dev/null)"
if [ "$code" != "0" ] || [ -z "$HASH" ]; then
  echo "$res" | jq -r '.raw_log // empty' 2>/dev/null >&2; tail -3 "$T/err" >&2
  die "The network didn't accept the transaction (code ${code:-none}). Nothing was staked."
fi
log "Sent: $HASH. Waiting for it to land in a block..."
for _ in $(seq 1 30); do
  sleep 2
  r="$(q tx "$HASH" 2>/dev/null)" || continue
  c="$(jq -r '.code' <<<"$r")"
  [ "$c" = "0" ] && break
  die "The transaction failed in the block: $(jq -r .raw_log <<<"$r")"
done
q staking validator "$VALOPER" >/dev/null 2>&1 || die "Transaction sent ($HASH) but the validator isn't visible yet. Check again in a minute: ./monitor/check-monitor.sh"
ok "Registered: $VALOPER"

log "Waiting for the first signed blocks..."
for _ in $(seq 1 20); do
  sleep 3
  vp="$(curl -fsS --max-time 5 http://127.0.0.1:26657/status | jq -r .result.validator_info.voting_power)"
  [ "${vp:-0}" != "0" ] && break
done
v="$(q staking validator "$VALOPER")"
echo "  status        $(jq -r '.validator.status // .status' <<<"$v")"
echo "  stake         $(up "$(jq -r '.validator.tokens // .tokens' <<<"$v")") UP"
echo "  voting power  ${vp:-0}"
if [ "${vp:-0}" != "0" ]; then
  ok "Signing blocks. Tell the Foundation your validator address: $VALOPER"
else
  warn "Registered but not signing yet. It usually starts within a block or two: sudo ./node/status.sh"
fi
