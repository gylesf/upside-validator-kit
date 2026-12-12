# Upside validator kit

Scripts to run an Upside mainnet validator (`upside_61873-1`, binary `v2.0.0`) with
Telegram/Slack alerts, a daily report and two Grafana dashboards (your validator;
the whole network and your earnings). Tested on Ubuntu 24.04.

## Recommended: one server (cheapest)

One server (an OVH VPS-4: 8 vCores, 24 GB, 200 GB NVMe) runs the validator **and** its monitoring.
The validator has no open ports: it dials out to the Upside Foundation's public
sentries. A free Healthchecks.io check alerts you if the whole server goes quiet.

```
  Foundation sentries + seed  ◄──── outbound P2P ────  OVH SERVER
                                                       ├─ upsided (validator, cosmovisor)
  You (Tailscale) ────────────── SSH, Grafana ───────► ├─ Prometheus · Alertmanager · Grafana
                                                       ├─ validator watcher (+ public RPC)
                                                       ├─ network & earnings exporter
  Telegram / Slack  ◄──────────── alerts, report ───── └─ daily report
  Healthchecks.io   ◄──────────── heartbeat every 5 min
```

Run everything as root (or with `sudo`) from inside this folder on the server.

```bash
# 0. fetch the kit (on the server, e.g. in the provider's web console), check it, unpack it
curl -fsSL -o k.zip https://github.com/gylesf/upside-validator-kit/raw/main/upside-validator-kit.zip
sha256sum k.zip                                     # compare with the checksum in the runbook
sudo apt-get install -y unzip && unzip -o k.zip && cd upside-validator-kit

# 1. base hardening + Tailscale
sudo ./bootstrap/00-bootstrap.sh validator
sudo ./bootstrap/tailscale-up.sh validator          # open the printed link to approve

# 2. node: install, create, sync (state sync takes about a minute)
sudo ./node/install-upsided.sh
sudo ./node/init-node.sh validator
sudo ./node/status.sh                               # repeat until "catching up : false"
sudo ./node/after-sync.sh
sudo ./node/more-peers.sh                           # without a sentry: more peers, outbound only

# 3. monitoring on the same server (asks for the Telegram token, Slack webhook, Healthchecks URL;
#    Enter skips any of them, and re-running later asks again for what is missing)
cp kit.env.example kit.env && nano kit.env         # VALOPER and VALIDATOR_LABEL
sudo ./monitor/setup-monitor.sh                     # optional: --chat <telegram group id>, skips the /start step
sudo ./monitor/test-alert.sh
sudo systemctl start upside-report
sudo ./monitor/check-monitor.sh                     # one-screen health check, any time

# 4. close public SSH once `ssh ubuntu@upside-validator` works over Tailscale
sudo ./bootstrap/firewall.sh validator --lock-ssh

# 5. consensus key, last: pick ONE
#    a) already registered with a key made elsewhere (that machine must be off for good):
sudo systemctl stop upsided
sudo ./node/import-consensus-key.sh /root/priv_validator_key.json upvaloper1...
sudo systemctl start upsided
sudo ./monitor/setup-monitor.sh                     # so monitoring follows the real key
#    b) not registered yet: register with this server's key (asks for the operator
#       wallet's recovery phrase, holds it in RAM only, wipes it, sends nothing until "yes")
sudo ./node/register-validator.sh --check            # no phrase: shows the chain's rules, simulates
sudo ./node/register-validator.sh 0.10              # commission as a fraction (0.10 = 10%, 1 = 100%)
```

Until step 5 the node follows the chain with a throwaway key and signs nothing.

Back up `priv_validator_key.json` once, offline. Never restore it onto a second running machine.

## Optional later: add a sentry or a separate monitor

- **Sentry** (public P2P shield): a second machine, `00-bootstrap.sh sentry`, `init-node.sh sentry`,
  then `connect-peers.sh` on both sides with each other's peer string. Add `SENTRY_TS_IP`
  to `kit.env` on the validator and re-run `setup-monitor.sh`.
- **Separate monitor box**: `00-bootstrap.sh monitor`, `install-upsided.sh --cli-only`,
  set `VALIDATOR_HEX` and `VALIDATOR_TS_IP` in `kit.env`, run `setup-monitor.sh` there.
  `make-user-data.sh <role>` builds a first-boot script for DigitalOcean droplets.

## What the monitoring shows
- **Upside validator** dashboard: status, signing, downtime allowance, peers, height, machine health.
- **Upside network & earnings** dashboard: what you've earned per day and in total, what's waiting
  to withdraw; every validator's stake, rank, commission, signing and missed blocks; block time,
  supply, new UP per day, total staked and the community pool. Kept for 180 days.
- The network numbers come from `monitor/exporter/upside-exporter.py` (systemd `upside-exporter`,
  127.0.0.1:9101), which reads your own node and falls back to the public RPC. Earnings totals
  count from the day it starts; they live in `/var/lib/upside-exporter/state.json`.

## Day to day
| Task | Command |
| --- | --- |
| Health check | `sudo ./node/status.sh` |
| Logs | `journalctl -u upsided -f` |
| Governance upgrades | automatic: `upside-autostage.timer` stages the binary named in the on-chain plan (checksum required) and posts to Telegram. Check now: `sudo upside-auto-stage --dry-run`. By hand: `sudo ./node/stage-upgrade.sh <plan> <url> <sha256>` |
| Report now / dry run | `sudo upside-daily-report` / `sudo upside-daily-report --dry-run` |
| Network exporter | `journalctl -u upside-exporter -n 50` · `curl -s 127.0.0.1:9101/metrics \| head` |
| Rewards, withdraw, unjail, vote | `./wallet/operator.sh status|withdraw|unjail|vote` (operator's own machine, never the server) |

## Pinned versions
upsided v2.0.0 (sha256 1279d570…a40b) · cosmovisor v1.7.3 · Prometheus v3.16.0 ·
Alertmanager v0.35.1 · Grafana 13.3.3 · cosmos-validator-watcher v0.16.5

## Tests
`promtool test rules tests/rules_test.yml` (alert rules) and `python3 tests/test_exporter.py`
(the exporter, against recorded mainnet responses in `tests/fixtures/`).
