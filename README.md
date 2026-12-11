# Upside validator kit

Scripts to run an Upside mainnet validator (`upside_61873-1`, binary `v2.0.0`) with
Telegram/Slack alerts, a daily report and Grafana. Tested on Ubuntu 24.04.

## Recommended: one server (cheapest)

One bare-metal server (OVH Rise-S) runs the validator **and** its monitoring.
The validator has no open ports: it dials out to the Upside Foundation's public
sentries. A free Healthchecks.io check alerts you if the whole server goes quiet.

```
  Foundation sentries + seed  ◄──── outbound P2P ────  OVH SERVER
                                                       ├─ upsided (validator, cosmovisor)
  You / helper (Tailscale) ───── SSH, Grafana ───────► ├─ Prometheus · Alertmanager · Grafana
                                                       ├─ validator watcher (+ public RPC)
  Telegram / Slack  ◄──────────── alerts, report ───── └─ daily report
  Healthchecks.io   ◄──────────── heartbeat every 5 min
```

Run everything as root (or with `sudo`) from inside this folder on the server.

```bash
# 0. copy the kit up and unpack it
scp upside-validator-kit.zip ubuntu@SERVER_IP:      # from your laptop
ssh ubuntu@SERVER_IP
sudo apt-get install -y unzip && unzip upside-validator-kit.zip && cd upside-validator-kit

# 1. base hardening + Tailscale
sudo ./bootstrap/00-bootstrap.sh validator
sudo ./bootstrap/tailscale-up.sh validator          # open the printed link to approve

# 2. node: install, create, sync (state sync takes about a minute)
sudo ./node/install-upsided.sh
sudo ./node/init-node.sh validator
sudo ./node/status.sh                               # repeat until "catching up : false"
sudo ./node/after-sync.sh

# 3. consensus key: pick ONE
#    a) already registered with a key made elsewhere:
sudo systemctl stop upsided
sudo ./node/import-consensus-key.sh /root/priv_validator_key.json upvaloper1...
sudo systemctl start upsided
#    b) not registered yet: print the pubkey for create-validator
sudo ./node/show-validator-pubkey.sh

# 4. monitoring on the same server (asks for the Telegram token, Slack webhook, Healthchecks URL)
cp kit.env.example kit.env && nano kit.env         # VALOPER and VALIDATOR_LABEL
sudo ./monitor/setup-monitor.sh
sudo ./monitor/test-alert.sh
sudo systemctl start upside-report

# 5. close public SSH once `ssh ubuntu@upside-validator` works over Tailscale
sudo ./bootstrap/firewall.sh validator --lock-ssh
```

Back up `priv_validator_key.json` once, offline. Never restore it onto a second running machine.

## Optional later: add a sentry or a separate monitor

- **Sentry** (public P2P shield): a second machine, `00-bootstrap.sh sentry`, `init-node.sh sentry`,
  then `connect-peers.sh` on both sides with each other's peer string. Add `SENTRY_TS_IP`
  to `kit.env` on the validator and re-run `setup-monitor.sh`.
- **Separate monitor box**: `00-bootstrap.sh monitor`, `install-upsided.sh --cli-only`,
  set `VALIDATOR_HEX` and `VALIDATOR_TS_IP` in `kit.env`, run `setup-monitor.sh` there.
  `make-user-data.sh <role>` builds a first-boot script for DigitalOcean droplets.

## Day to day
| Task | Command |
| --- | --- |
| Health check | `sudo ./node/status.sh` |
| Logs | `journalctl -u upsided -f` |
| Stage a governance upgrade | `sudo ./node/stage-upgrade.sh <plan> <url> <sha256>` |
| Report now / dry run | `sudo upside-daily-report` / `sudo upside-daily-report --dry-run` |
| Rewards, withdraw, unjail, vote | `./wallet/operator.sh status|withdraw|unjail|vote` (operator's own machine, never the server) |

## Pinned versions
upsided v2.0.0 (sha256 1279d570…a40b) · cosmovisor v1.7.3 · Prometheus v3.16.0 ·
Alertmanager v0.35.1 · Grafana 13.3.3 · cosmos-validator-watcher v0.16.5
