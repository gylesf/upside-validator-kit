# shellcheck shell=bash disable=SC2034
# Shared settings and helpers for the Upside validator kit.
# Sourced by every script; not run directly.

set -euo pipefail

# ---------------------------------------------------------------------------
# Network constants (from the Upside repo, docs/networks/mainnet.md, v2.0.1)
# ---------------------------------------------------------------------------
CHAIN_ID="upside_61873-1"
UPSIDE_VERSION="v2.0.0"
UPSIDE_URL="https://github.com/Upside-Foundation/upside/releases/download/v2.0.0/upsided-v2.0.0-linux-amd64"
UPSIDE_SHA256="1279d570c0a031bcd0b7c7ce4aa379b3de9f6bae984feffe894bc357de6ca40b"

GENESIS_URL="https://raw.githubusercontent.com/Upside-Foundation/upside/v2.0.1/assets/mainnet/genesis.json"
GENESIS_SHA256="e34bf9628164ba43375186b1118c8aaef82d2be08d4685d9e8cca68ad356aa50"

# Cosmovisor swaps binaries automatically at governance upgrade heights.
# No checksum file is published upstream; this is the SHA-256 of the
# official GitHub release tarball, recorded on 2026-12-11.
COSMOVISOR_URL="https://github.com/cosmos/cosmos-sdk/releases/download/cosmovisor%2Fv1.7.3/cosmovisor-v1.7.3-linux-amd64.tar.gz"
COSMOVISOR_SHA256="3df6ef38cf976b00d226f391dc6866b8dc4040fc2f1b4a780d248f6e1cc9332e"

SEEDS="7c1e6a83b2e5308428c1164091c6a5765d79a184@3.135.80.240:26656"
FOUNDATION_PEERS="1bfb165a3fa4b3a8ccbd55fabd3ecf8117e88bd6@3.19.153.80:26656,9d8723c3fec856b80d5357f480c984b923b2c729@18.225.42.62:26656"
FOUNDATION_PEER_IDS="1bfb165a3fa4b3a8ccbd55fabd3ecf8117e88bd6,9d8723c3fec856b80d5357f480c984b923b2c729"

# Public CometBFT RPC. Keep the trailing slash for `upsided --node`.
PUBLIC_RPC="https://rpc.mainnet.upside.net/tendermint"
PUBLIC_RPC_NODE="https://rpc.mainnet.upside.net:443/tendermint/"

# ---------------------------------------------------------------------------
# Local layout
# ---------------------------------------------------------------------------
NODE_USER="upside"
NODE_USER_HOME="/home/${NODE_USER}"
NODE_HOME="${NODE_USER_HOME}/.upside-mainnet"
BIN_STORE="/opt/upside/bin"
SERVICE_NAME="upsided"
KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m OK\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mSTOP\033[0m %s\n' "$*" >&2; exit 1; }

require_root() {
  [ "$(id -u)" -eq 0 ] || die "Run this as root (prefix with sudo)."
}

# Load kit.env if present (values the operator fills in once).
load_env() {
  local f="${KIT_ENV:-${KIT_DIR}/kit.env}"
  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    . "$f"
  fi
}

# Download a URL to a path and check its SHA-256. Stops on mismatch.
fetch_verified() {
  local url="$1" dest="$2" sha="$3"
  log "Downloading $(basename "$dest")"
  curl -fL --retry 5 --retry-delay 3 -o "$dest.part" "$url"
  printf '%s  %s\n' "$sha" "$dest.part" | sha256sum --check --status - \
    || { rm -f "$dest.part"; die "Checksum mismatch for $url"; }
  mv "$dest.part" "$dest"
  ok "Checksum verified: $(basename "$dest")"
}

# Run a command as the node user with the right HOME.
as_node() {
  sudo -u "$NODE_USER" -H env HOME="$NODE_USER_HOME" "$@"
}

# The upsided binary currently selected by cosmovisor (or the staged one).
upsided_bin() {
  if [ -x "$NODE_HOME/cosmovisor/current/bin/upsided" ]; then
    echo "$NODE_HOME/cosmovisor/current/bin/upsided"
  else
    echo "$BIN_STORE/upsided-$UPSIDE_VERSION"
  fi
}

# Set a value in config.toml or app.toml with the binary's own config tool,
# then read it back to make sure it stuck.
cfg_set() {
  local file="$1" key="$2" value="$3" bin got
  bin="$(upsided_bin)"
  as_node "$bin" config set "$file" "$key" "$value" --skip-validate --home "$NODE_HOME" >/dev/null
  got="$(as_node "$bin" config get "$file" "$key" --home "$NODE_HOME" 2>/dev/null | tr -d '"')"
  [ "$got" = "$value" ] || die "Could not set $file:$key (wanted '$value', got '$got')"
}

# Write and (re)start the status-report timer. $1 = "HH:MM[,HH:MM...]", $2 = timezone.
write_report_timer() {
  local times="$1" tz="$2" t arr
  IFS=, read -ra arr <<<"$times"
  {
    printf '[Unit]\nDescription=Upside validator status report\n\n[Timer]\n'
    for t in "${arr[@]}"; do printf 'OnCalendar=*-*-* %s:00 %s\n' "$t" "$tz"; done
    printf 'Persistent=true\n\n[Install]\nWantedBy=timers.target\n'
  } >/etc/systemd/system/upside-report.timer
  systemctl daemon-reload
  systemctl enable upside-report.timer >/dev/null 2>&1
  systemctl restart upside-report.timer
}

tailscale_ip() {
  command -v tailscale >/dev/null 2>&1 && tailscale ip -4 2>/dev/null | head -n1 || true
}

public_ip() {
  curl -fsS -4 --max-time 5 https://api.ipify.org 2>/dev/null \
    || curl -fsS -4 --max-time 5 https://ifconfig.me 2>/dev/null || true
}

confirm() {
  local prompt="$1" reply
  read -r -p "$prompt [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]]
}
