#!/usr/bin/env bash
# Sign the Upside Discord "/verify start" note with the operator key, offline.
# Nothing is broadcast: the bot's fake chain id means the signature is useless
# anywhere else. The recovery phrase is read without showing it, held in RAM
# only, and wiped as soon as the note is signed.
#
# Usage:  sudo ./node/discord-verify.sh "Upside Discord: verify user NAME (id ...) as this validator. nonce=... exp=..."
#
# Prints the result for "/verify submit" and, if Telegram alerts are set up,
# also posts it to your alerts group so you can tap to copy it.
source "$(dirname "$0")/../lib.sh"
require_root
load_env

NOTE="${1:-}"
CHAIN="${VERIFY_CHAIN:-upsidediscordverify_1000000-1}"
[[ "$NOTE" =~ ^Upside\ Discord:\ verify\ user\ (.+)\ \(id\ ([0-9]+)\)\ as\ this\ validator\.\ nonce=[A-Za-z0-9_-]+\ exp=([0-9]+)$ ]] \
  || die "That doesn't look like the note from /verify start. Paste the whole --note text in quotes."
USER_NAME="${BASH_REMATCH[1]}"; USER_ID="${BASH_REMATCH[2]}"; EXP="${BASH_REMATCH[3]}"
[ "$EXP" -gt "$(date +%s)" ] || die "This note expired at $(date -u -d "@$EXP" '+%H:%M UTC'). Run /verify start again for a fresh one."
: "${VALOPER:?Set VALOPER in kit.env}"

bin="$(upsided_bin)"
ACC="$("$bin" debug addr "$VALOPER" 2>/dev/null | awk '/^Bech32 Acc:/ {print $3}' || true)"
[[ "$ACC" == up1* ]] || die "VALOPER in kit.env doesn't look like an upvaloper1... address"

T="$(mktemp -d /dev/shm/upside-verify.XXXXXX)"; chmod 700 "$T"
trap 'rm -rf "$T"' EXIT
trap 'echo; rm -rf "$T"; exit 130' INT TERM
K=(--keyring-backend test --keyring-dir "$T" --home "$T")

echo
echo "  Discord account   $USER_NAME (id $USER_ID)"
echo "  validator         $VALOPER"
echo "  signing wallet    $ACC"
echo "  note expires      $(date -u -d "@$EXP" '+%H:%M UTC')"
echo
echo "Only continue if that Discord account is yours."

"$bin" tx bank send "$ACC" "$ACC" 1aup --generate-only --chain-id "$CHAIN" --note "$NOTE" --home "$T" \
  >"$T/unsigned.json" 2>"$T/err" || die "Couldn't build the note: $(tail -1 "$T/err")"

echo
echo "Paste the 12 or 24-word recovery phrase for $ACC and press Enter."
read -r -s -p "(nothing will show while you paste) " MN; echo
words=$(wc -w <<<"$MN")
case "$words" in 12|15|18|21|24) ;; *) MN=""; die "That was $words words; a recovery phrase has 12 or 24.";; esac
printf '%s' "$MN" | "$bin" keys add op --recover "${K[@]}" --output json >/dev/null 2>"$T/err" \
  || { MN=""; die "That phrase wasn't accepted: $(tail -1 "$T/err")"; }
MN=""
GOT="$("$bin" keys show op -a "${K[@]}")"
[ "$GOT" = "$ACC" ] || die "That phrase opens $GOT, not $ACC. Nothing was signed; the key has been wiped."
ok "Phrase matches $ACC"

"$bin" tx sign "$T/unsigned.json" --from op --offline --chain-id "$CHAIN" --account-number 0 --sequence 0 \
  --sign-mode direct "${K[@]}" >"$T/signed.json" 2>"$T/err" || die "Signing failed: $(tail -1 "$T/err")"
rm -rf "$T/keyring-test"                                   # done with the key
OUT="$("$bin" tx encode "$T/signed.json" --home "$T" 2>"$T/err")" || die "Couldn't encode: $(tail -1 "$T/err")"
ok "Signed. The key has been wiped."

echo
echo "Paste this into /verify submit in Discord:"
echo
echo "$OUT"
echo

SECRETS=/etc/upside-monitor/secrets.env
# shellcheck disable=SC1090
[ -f "$SECRETS" ] && . "$SECRETS"
if [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]; then
  if curl -fsS --max-time 20 -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
      --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "parse_mode=HTML" \
      --data-urlencode "text=Discord /verify submit for ${USER_NAME} (tap to copy):
<code>${OUT}</code>" >/dev/null; then
    ok "Also posted to your Telegram alerts group: tap the code there to copy it."
  fi
fi
