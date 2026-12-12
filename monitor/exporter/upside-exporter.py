#!/usr/bin/env python3
"""Upside network and earnings exporter for Prometheus.

Reads the chain through a CometBFT RPC (your own node first, the public RPC as a
fallback) and serves metrics on http://127.0.0.1:9101/metrics:

  network     height, block time, supply, staked, community pool, validators
  validators  stake, rank, commission, jailed, signed / missed / proposed blocks
  earnings    your commission and self-stake rewards waiting, operator balance,
              and running totals of what you've earned and withdrawn

Standard library only (Ubuntu 24.04's python3). Chain state comes from
abci_query with hand-decoded protobuf, so it needs no REST API and no CLI.

Settings (environment):
  RPC_URLS        comma-separated RPC base URLs, tried in order
                  e.g. http://127.0.0.1:26657,https://rpc.mainnet.upside.net/tendermint
  VALOPER         your upvaloper1... address (optional; enables the earnings metrics)
  LISTEN          host:port to serve on (default 127.0.0.1:9101)
  STATE_DIR       where running totals are kept (default /var/lib/upside-exporter)
  POLL_SECONDS    how often to look for new blocks (default 15)
  CHAIN_SECONDS   how often to read staking / supply / rewards (default 60)
  BACKFILL        blocks to read back on a fresh start (default 100)
"""
import base64
import calendar
import hashlib
import json
import os
import sys
import threading
import time
import urllib.parse
import urllib.request
from collections import deque
from decimal import Decimal, getcontext
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

getcontext().prec = 80
DENOM = "aup"
E18 = Decimal(10) ** 18
E36 = Decimal(10) ** 36
BONDED = 3  # cosmos.staking.v1beta1.BondStatus BOND_STATUS_BONDED


# --------------------------------------------------------------------- protobuf
def _varint(buf, i):
    shift = result = 0
    while True:
        b = buf[i]
        i += 1
        result |= (b & 0x7F) << shift
        if not b & 0x80:
            return result, i
        shift += 7


def pb_decode(buf):
    """Decode one protobuf message into {field_number: [values]}.

    Length-delimited fields stay as bytes; nested messages are decoded on demand."""
    out, i = {}, 0
    while i < len(buf):
        key, i = _varint(buf, i)
        field, wire = key >> 3, key & 7
        if wire == 0:
            val, i = _varint(buf, i)
        elif wire == 1:
            val, i = buf[i:i + 8], i + 8
        elif wire == 2:
            n, i = _varint(buf, i)
            val, i = buf[i:i + n], i + n
        elif wire == 5:
            val, i = buf[i:i + 4], i + 4
        else:
            raise ValueError(f"unsupported wire type {wire}")
        out.setdefault(field, []).append(val)
    return out


def pb_first(msg, field, default=None):
    v = msg.get(field)
    return v[0] if v else default


def pb_str(msg, field):
    v = pb_first(msg, field, b"")
    return v.decode() if isinstance(v, (bytes, bytearray)) else str(v)


def _enc_varint(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def pb_bytes(field, data):
    data = data.encode() if isinstance(data, str) else data
    return _enc_varint(field << 3 | 2) + _enc_varint(len(data)) + data


def pb_uint(field, n):
    return _enc_varint(field << 3) + _enc_varint(n)


def int_amount(s):
    """sdk.Int string (base units) -> Decimal UP."""
    return Decimal(s or "0") / E18


def dec_amount(s):
    """LegacyDec string of base units -> Decimal UP. In protobuf a LegacyDec is an
    integer string scaled by 1e18; accept a plain decimal string too."""
    s = s or "0"
    if "." in s:
        return Decimal(s) / E18
    return Decimal(s) / E36


def dec_ratio(s):
    """LegacyDec string of a ratio (commission rate) -> Decimal."""
    s = s or "0"
    return Decimal(s) if "." in s else Decimal(s) / E18


def coins(msgs, dec=False):
    """Sum the aup amount in a repeated Coin / DecCoin field."""
    total = Decimal(0)
    for raw in msgs or []:
        c = pb_decode(raw)
        if pb_str(c, 1) == DENOM:
            total += dec_amount(pb_str(c, 2)) if dec else int_amount(pb_str(c, 2))
    return total


def cons_address(ed25519_key):
    return hashlib.sha256(ed25519_key).digest()[:20].hex().upper()


# --------------------------------------------------------------------- RPC
class RPC:
    def __init__(self, urls, timeout=10):
        self.urls = [u.rstrip("/") for u in urls if u.strip()]
        self.timeout = timeout
        self.base = None
        self.errors = 0

    def _get(self, base, path, params=None):
        url = base + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        req = urllib.request.Request(url, headers={"User-Agent": "upside-exporter/1"})
        with urllib.request.urlopen(req, timeout=self.timeout) as r:
            body = json.load(r)
        if "error" in body and body["error"]:
            raise RuntimeError(f"{path}: {body['error']}")
        return body["result"]

    def choose(self):
        """Pick the first RPC that answers and isn't catching up (else the first that answers)."""
        fallback = None
        for base in self.urls:
            try:
                st = self._get(base, "/status")
            except Exception:
                self.errors += 1
                continue
            if not st["sync_info"].get("catching_up"):
                self.base = base
                return st
            fallback = fallback or (base, st)
        if fallback:
            self.base = fallback[0]
            return fallback[1]
        self.base = None
        raise RuntimeError("no RPC reachable")

    def get(self, path, params=None):
        try:
            return self._get(self.base, path, params)
        except Exception:
            self.errors += 1
            raise

    def abci(self, path, data=b""):
        res = self.get("/abci_query", {"path": f'"{path}"', "data": "0x" + data.hex()})
        resp = res["response"]
        if int(resp.get("code", 0)) != 0:
            raise RuntimeError(f"{path}: {resp.get('log')}")
        return pb_decode(base64.b64decode(resp.get("value") or ""))


# --------------------------------------------------------------------- bech32
_B32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"


def _b32_polymod(values):
    gen = [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]
    chk = 1
    for v in values:
        top = chk >> 25
        chk = (chk & 0x1FFFFFF) << 5 ^ v
        for i in range(5):
            chk ^= gen[i] if (top >> i) & 1 else 0
    return chk


def _b32_hrp(hrp):
    return [ord(c) >> 5 for c in hrp] + [0] + [ord(c) & 31 for c in hrp]


def account_of(valoper, prefix="up"):
    """upvaloper1... -> the operator's own account address (same bytes, account prefix)."""
    s = valoper.strip().lower()
    hrp, _, rest = s.rpartition("1")
    data = [_B32.index(c) for c in rest]
    if not hrp or _b32_polymod(_b32_hrp(hrp) + data) != 1:
        raise ValueError(f"not a valid bech32 address: {valoper}")
    data = data[:-6]
    chk = _b32_polymod(_b32_hrp(prefix) + data + [0] * 6) ^ 1
    return prefix + "1" + "".join(_B32[d] for d in data + [(chk >> 5 * (5 - i)) & 31 for i in range(6)])


# --------------------------------------------------------------------- chain reads
def read_validators(rpc):
    """All staking validators, keyed by consensus address."""
    vals, key, seen = {}, None, set()
    while len(seen) < 50:
        page = pb_uint(3, 200) + (pb_bytes(1, key) if key else b"")
        resp = rpc.abci("/cosmos.staking.v1beta1.Query/Validators", pb_bytes(2, page))
        for raw in resp.get(1, []):
            v = pb_decode(raw)
            any_pk = pb_decode(pb_first(v, 2, b""))
            pk = pb_decode(pb_first(any_pk, 2, b""))
            key_bytes = pb_first(pk, 1, b"")
            desc = pb_decode(pb_first(v, 7, b""))
            comm = pb_decode(pb_first(v, 10, b""))
            rates = pb_decode(pb_first(comm, 1, b""))
            addr = cons_address(key_bytes) if key_bytes else ""
            vals[addr or pb_str(v, 1)] = {
                "valoper": pb_str(v, 1),
                "address": addr,
                "moniker": pb_str(desc, 1).strip() or pb_str(v, 1)[:20],
                "jailed": 1 if pb_first(v, 3, 0) else 0,
                "bonded": 1 if pb_first(v, 4, 0) == BONDED else 0,
                "tokens": int_amount(pb_str(v, 5)),
                "commission": dec_ratio(pb_str(rates, 1)),
            }
        pag = pb_decode(pb_first(resp, 2, b""))
        key = pb_first(pag, 1, b"")
        if not key or key in seen:
            return vals
        seen.add(key)
    return vals


def read_chain(rpc):
    pool = pb_decode(pb_first(rpc.abci("/cosmos.staking.v1beta1.Query/Pool"), 1, b""))
    supply = rpc.abci("/cosmos.bank.v1beta1.Query/SupplyOf", pb_bytes(1, DENOM))
    cpool = rpc.abci("/cosmos.distribution.v1beta1.Query/CommunityPool")
    return {
        "not_bonded": int_amount(pb_str(pool, 1)),
        "bonded": int_amount(pb_str(pool, 2)),
        "supply": coins(supply.get(1, [])),
        "community_pool": coins(cpool.get(1, []), dec=True),
    }


def read_own(rpc, valoper):
    """Operator wallet balance (always) and, once registered, the rewards waiting."""
    operator = account_of(valoper)
    bal = rpc.abci("/cosmos.bank.v1beta1.Query/Balance", pb_bytes(1, operator) + pb_bytes(2, DENOM))
    out = {"operator": operator, "registered": False, "balance": coins(bal.get(1, [])),
           "self_rewards": Decimal(0), "commission": Decimal(0)}
    try:
        info = rpc.abci("/cosmos.distribution.v1beta1.Query/ValidatorDistributionInfo", pb_bytes(1, valoper))
    except RuntimeError:  # not registered yet
        return out
    out.update(registered=True, self_rewards=coins(info.get(2, []), dec=True),
               commission=coins(info.get(3, []), dec=True))
    return out


# --------------------------------------------------------------------- state
class State:
    """Running totals that must survive restarts."""

    def __init__(self, path):
        self.path = path
        self.data = {"last_height": 0, "signed": {}, "missed": {}, "proposed": {},
                     "earned": "0", "withdrawn": "0", "outstanding": None}
        try:
            with open(path) as f:
                self.data.update(json.load(f))
        except (OSError, ValueError):
            pass

    def save(self):
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(self.data, f)
        os.replace(tmp, self.path)

    def bump(self, kind, addr, n=1):
        self.data[kind][addr] = self.data[kind].get(addr, 0) + n

    def track_rewards(self, waiting):
        """Turn the amounts waiting to be withdrawn into running totals.

        `waiting` maps each pot (commission, self-stake rewards) to its current amount.
        Each pot is withdrawn whole, so a drop means a withdrawal: the previous amount
        counts as withdrawn and whatever is there now as freshly earned."""
        prev = self.data.get("outstanding")
        if not isinstance(prev, dict):
            prev = {}
        earned, withdrawn = Decimal(self.data["earned"]), Decimal(self.data["withdrawn"])
        for pot, now in waiting.items():
            before = prev.get(pot)
            if before is None:
                earned += now               # first sight: count what's already waiting
                continue
            before = Decimal(before)
            if now >= before:
                earned += now - before
            else:
                withdrawn += before
                earned += now
        self.data.update(earned=str(earned), withdrawn=str(withdrawn),
                         outstanding={k: str(v) for k, v in waiting.items()})


# --------------------------------------------------------------------- exporter
class Exporter:
    def __init__(self, env):
        self.rpc = RPC((env.get("RPC_URLS") or "http://127.0.0.1:26657").split(","))
        self.valoper = (env.get("VALOPER") or "").strip()
        state_dir = env.get("STATE_DIR", "/var/lib/upside-exporter")
        os.makedirs(state_dir, exist_ok=True)
        self.state = State(os.path.join(state_dir, "state.json"))
        self.poll = float(env.get("POLL_SECONDS", 15))
        self.chain_every = float(env.get("CHAIN_SECONDS", 60))
        self.backfill = int(env.get("BACKFILL", 100))
        self.max_blocks = int(env.get("MAX_BLOCKS_PER_POLL", 300))
        self.lock = threading.Lock()
        self.text = "# no data yet\n"
        self.status = {}
        self.valset = []          # consensus addresses in commit order, latest set
        self.valset_power = {}
        self.vals = {}            # consensus address -> staking info
        self.chain = {}
        self.own = None
        self.block_times = deque(maxlen=101)
        self.last_chain = 0.0
        self.last_ok = 0.0
        self.up = 0

    # -- blocks -------------------------------------------------------------
    def load_valset(self, height=None):
        params = {"per_page": 100}
        if height:
            params["height"] = height
        res = self.rpc.get("/validators", params)
        vs = res["validators"]
        self.valset = [v["address"] for v in vs]
        self.valset_power = {v["address"]: int(v["voting_power"]) for v in vs}
        return self.valset

    def process_block(self, h):
        b = self.rpc.get("/block", {"height": h})["block"]
        hdr = b["header"]
        self.state.bump("proposed", hdr["proposer_address"])
        ts = hdr["time"]
        self.block_times.append(_parse_time(ts))
        sigs = b.get("last_commit", {}).get("signatures", [])
        if sigs and h > 1:
            # Signers carry their address; absent validators don't, so work out who
            # was missing from the set at h-1 (reloaded if this commit doesn't fit it).
            signers = {s["validator_address"] for s in sigs
                       if int(s.get("block_id_flag", 1)) != 1 and s.get("validator_address")}
            members = set(self.valset)
            if len(sigs) != len(members) or not signers <= members:
                members = set(self.load_valset(h - 1))
            for addr in signers:
                self.state.bump("signed", addr)
            for addr in members - signers:
                self.state.bump("missed", addr)
        self.state.data["last_height"] = h

    def poll_blocks(self, status):
        si = status["sync_info"]
        latest = int(si["latest_block_height"])
        earliest = int(si.get("earliest_block_height") or 1)
        last = int(self.state.data.get("last_height") or 0)
        start = last + 1 if last else latest - self.backfill + 1
        start = max(start, latest - self.max_blocks + 1, earliest + 1)
        if not self.valset:
            self.load_valset()
        for h in range(start, latest + 1):
            self.process_block(h)
        self.status = {"height": latest, "time": _parse_time(si["latest_block_time"])}

    # -- one cycle ----------------------------------------------------------
    def cycle(self):
        try:
            status = self.rpc.choose()
            self.poll_blocks(status)
            if time.time() - self.last_chain >= self.chain_every or not self.vals:
                self.load_valset()
                self.vals = read_validators(self.rpc)
                self.chain = read_chain(self.rpc)
                if self.valoper:
                    try:
                        self.own = read_own(self.rpc, self.valoper)
                    except Exception as e:  # e.g. a bad VALOPER: keep the network side going
                        self.own = None
                        print(f"earnings not read for {self.valoper}: {e}", file=sys.stderr, flush=True)
                    if self.own and self.own["registered"]:
                        self.state.track_rewards({"commission": self.own["commission"], "self": self.own["self_rewards"]})
                self.last_chain = time.time()
            self.state.save()
            self.last_ok = time.time()
            self.up = 1
        except Exception as e:  # keep serving the last good data
            self.up = 0
            print(f"poll failed: {e}", file=sys.stderr, flush=True)
        with self.lock:
            self.text = self.render()

    def run(self):
        while True:
            t0 = time.time()
            self.cycle()
            time.sleep(max(1.0, self.poll - (time.time() - t0)))

    # -- metrics text ---------------------------------------------------------
    def render(self):
        m = Metrics()
        m.add("upside_exporter_up", "gauge", "1 if the last poll of the chain worked", self.up)
        m.add("upside_exporter_last_success_timestamp_seconds", "gauge", "Unix time of the last good poll", self.last_ok)
        m.add("upside_exporter_rpc_errors_total", "counter", "RPC calls that failed", self.rpc.errors)
        if self.rpc.base:
            m.add("upside_exporter_rpc_info", "gauge", "The RPC currently in use", 1, {"url": self.rpc.base})
        if self.status:
            m.add("upside_chain_height", "gauge", "Latest block height", self.status["height"])
            m.add("upside_chain_latest_block_timestamp_seconds", "gauge", "Time of the latest block", self.status["time"])
        if len(self.block_times) > 1:
            span = self.block_times[-1] - self.block_times[0]
            m.add("upside_chain_block_time_seconds", "gauge", "Average block time over the last 100 blocks",
                  span / (len(self.block_times) - 1))
        if self.chain:
            c = self.chain
            m.add("upside_supply_up", "gauge", "Total UP supply", c["supply"])
            m.add("upside_staking_bonded_up", "gauge", "UP staked with active validators", c["bonded"])
            m.add("upside_staking_not_bonded_up", "gauge", "UP staked with inactive or unbonding validators", c["not_bonded"])
            m.add("upside_community_pool_up", "gauge", "UP in the community pool", c["community_pool"])
        if self.vals:
            vals = list(self.vals.values())
            bonded = sorted((v for v in vals if v["bonded"]), key=lambda v: v["tokens"], reverse=True)
            rank = {v["valoper"]: i + 1 for i, v in enumerate(bonded)}
            total_bonded = sum((v["tokens"] for v in bonded), Decimal(0)) or Decimal(1)
            m.add("upside_validators_total", "gauge", "Registered validators", len(vals))
            m.add("upside_validators_bonded", "gauge", "Validators in the active set", len(bonded))
            m.add("upside_validators_jailed", "gauge", "Jailed validators", sum(v["jailed"] for v in vals))
            m.add("upside_validators_signing_set", "gauge", "Validators in the latest consensus set", len(self.valset))
            # Per-validator series, in a stable order (stake, largest first).
            for v in sorted(vals, key=lambda v: v["tokens"], reverse=True):
                lab = {"moniker": v["moniker"], "valoper": v["valoper"], "address": v["address"],
                       "self": "1" if v["valoper"] == self.valoper else "0"}
                a = v["address"]
                m.add("upside_validator_tokens_up", "gauge", "Stake on the validator", v["tokens"], lab)
                m.add("upside_validator_stake_share", "gauge", "Share of all active stake",
                      v["tokens"] / total_bonded if v["bonded"] else 0, lab)
                m.add("upside_validator_bonded", "gauge", "1 if in the active set", v["bonded"], lab)
                m.add("upside_validator_jailed", "gauge", "1 if jailed", v["jailed"], lab)
                m.add("upside_validator_commission_rate", "gauge", "Commission rate (0-1)", v["commission"], lab)
                m.add("upside_validator_rank", "gauge", "Position by stake among active validators (0 = not active)",
                      rank.get(v["valoper"], 0), lab)
                m.add("upside_validator_voting_power", "gauge", "CometBFT voting power",
                      self.valset_power.get(a, 0), lab)
                m.add("upside_validator_signed_blocks_total", "counter", "Blocks this validator signed",
                      self.state.data["signed"].get(a, 0), lab)
                m.add("upside_validator_missed_blocks_total", "counter", "Blocks this validator missed while in the set",
                      self.state.data["missed"].get(a, 0), lab)
                m.add("upside_validator_proposed_blocks_total", "counter", "Blocks this validator proposed",
                      self.state.data["proposed"].get(a, 0), lab)
        if self.own:
            o = self.own
            m.add("upside_own_operator_balance_up", "gauge", "UP in the operator (owner) wallet", o["balance"])
        if self.own and self.own["registered"]:
            m.add("upside_own_commission_waiting_up", "gauge", "Your commission waiting to be withdrawn", o["commission"])
            m.add("upside_own_self_rewards_waiting_up", "gauge", "Rewards on your self-stake waiting to be withdrawn", o["self_rewards"])
            m.add("upside_own_earned_up_total", "counter", "Commission plus self-stake rewards earned since tracking began",
                  Decimal(self.state.data["earned"]))
            m.add("upside_own_withdrawn_up_total", "counter", "Rewards withdrawn since tracking began",
                  Decimal(self.state.data["withdrawn"]))
        return m.text()


class Metrics:
    def __init__(self):
        self.meta, self.lines = {}, {}

    def add(self, name, kind, help_, value, labels=None):
        self.meta.setdefault(name, (kind, help_))
        lab = ""
        if labels:
            lab = "{" + ",".join(f'{k}="{_esc(str(v))}"' for k, v in labels.items()) + "}"
        self.lines.setdefault(name, []).append(f"{name}{lab} {_num(value)}")

    def text(self):
        out = []
        for name, (kind, help_) in self.meta.items():
            out += [f"# HELP {name} {help_}", f"# TYPE {name} {kind}"] + self.lines[name]
        return "\n".join(out) + "\n"


def _esc(s):
    return s.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def _num(v):
    if isinstance(v, Decimal):
        v = float(v)
    if isinstance(v, float):
        return repr(v)
    return str(v)


def _parse_time(ts):
    """RFC 3339 with nanoseconds -> Unix seconds (float)."""
    ts = ts.rstrip("Z")
    main, _, frac = ts.partition(".")
    t = calendar.timegm(time.strptime(main, "%Y-%m-%dT%H:%M:%S"))
    return t + (float("0." + frac[:9]) if frac else 0.0)


def serve(exp, listen):
    host, port = listen.rsplit(":", 1)

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.split("?")[0] != "/metrics":
                self.send_response(404)
                self.end_headers()
                return
            with exp.lock:
                body = exp.text.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    ThreadingHTTPServer((host, int(port)), Handler).serve_forever()


def main():
    exp = Exporter(os.environ)
    if "--once" in sys.argv:  # one poll, print the metrics, exit (for testing)
        exp.cycle()
        sys.stdout.write(exp.text)
        return 0 if exp.up else 1
    threading.Thread(target=serve, args=(exp, os.environ.get("LISTEN", "127.0.0.1:9101")), daemon=True).start()
    exp.run()


if __name__ == "__main__":
    sys.exit(main())
