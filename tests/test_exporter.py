#!/usr/bin/env python3
"""Offline test for monitor/exporter/upside-exporter.py.

Serves a fake CometBFT RPC whose abci_query answers are real mainnet responses
(tests/fixtures/abci.json) and whose blocks are made up, runs the exporter
against it twice, and checks the metrics.  Run:  python3 tests/test_exporter.py
"""
import base64
import importlib.util
import json
import os
import sys
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("exp", os.path.join(HERE, "..", "monitor", "exporter", "upside-exporter.py"))
exp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(exp)
ABCI = json.load(open(os.path.join(HERE, "fixtures", "abci.json")))

def _pk_of(i):
    resp = exp.pb_decode(base64.b64decode(ABCI["/cosmos.staking.v1beta1.Query/Validators"]))
    v = exp.pb_decode(resp[1][i])
    return exp.pb_first(exp.pb_decode(exp.pb_first(exp.pb_decode(exp.pb_first(v, 2)), 2)), 1)


SEKOYA_PK = _pk_of(0)
assert _pk_of(1) == base64.b64decode("qujaQZ9BHjBaUhuaWfnbTmkbtqSuo4h5gnQuai5Mypw=")
UPSIDE1_PK = base64.b64decode("qujaQZ9BHjBaUhuaWfnbTmkbtqSuo4h5gnQuai5Mypw=")
SEKOYA = exp.cons_address(SEKOYA_PK)
UPSIDE1 = exp.cons_address(UPSIDE1_PK)
# The live /validators call returned this address for upside-1's key.
assert UPSIDE1 == "60B5F1B7A1981C4FAD39201F768FA4A2E7494470", UPSIDE1

CHAIN = {"latest": 1010, "rewards_scale": 1}
# Sekoya is absent from the commits carried in blocks 1003 and 1004 (i.e. heights 1002, 1003).
ABSENT = {1003: SEKOYA, 1004: SEKOYA}


def block(h):
    sigs = []
    for addr in (UPSIDE1, SEKOYA):
        if ABSENT.get(h) == addr:
            sigs.append({"block_id_flag": 1, "validator_address": "", "signature": None})
        else:
            sigs.append({"block_id_flag": 2, "validator_address": addr})
    t = 1797015000 + 6 * h
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + ".5Z"
    return {"block": {"header": {"height": str(h), "time": stamp,
                                 "proposer_address": UPSIDE1 if h % 2 else SEKOYA},
                      "last_commit": {"height": str(h - 1), "signatures": sigs}}}


class Fake(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        p = u.path
        if p == "/status":
            res = {"sync_info": {"latest_block_height": str(CHAIN["latest"]), "earliest_block_height": "900",
                                 "latest_block_time": "2026-12-11T18:56:16.951801082Z", "catching_up": False}}
        elif p == "/validators":
            res = {"validators": [{"address": a, "voting_power": "100000000"} for a in (UPSIDE1, SEKOYA)]}
        elif p == "/block":
            res = block(int(q["height"]))
        elif p == "/abci_query":
            path = q["path"].strip('"')
            val = ABCI[path]
            if path.endswith("Query/Validators"):
                req = exp.pb_decode(bytes.fromhex(q.get("data", "0x")[2:]))
                page = exp.pb_decode(exp.pb_first(req, 2, b""))
                if exp.pb_first(page, 1):          # second page: nothing more
                    val = ""
            if path.endswith("ValidatorDistributionInfo") and CHAIN.get("unregistered"):
                body = json.dumps({"jsonrpc": "2.0", "id": -1, "result": {"response": {
                    "code": 5, "log": "validator does not exist", "value": None}}}).encode()
                self.send_response(200)
                self.end_headers()
                self.wfile.write(body)
                return
            if path.endswith("ValidatorDistributionInfo") and CHAIN["rewards_scale"] != 1:
                # Simulate a withdrawal: the waiting rewards drop to (almost) nothing.
                val = base64.b64encode(
                    exp.pb_bytes(1, "up1qkrgkeyetaccwgrln27wgz8sm2evaltkk2ak7t")
                    + exp.pb_bytes(2, exp.pb_bytes(1, "aup") + exp.pb_bytes(2, "5" + "0" * 36))
                    + exp.pb_bytes(3, exp.pb_bytes(1, "aup") + exp.pb_bytes(2, "7" + "0" * 36))).decode()
            res = {"response": {"code": 0, "value": val}}
        else:
            self.send_response(404)
            self.end_headers()
            return
        body = json.dumps({"jsonrpc": "2.0", "id": -1, "result": res}).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def metrics(text):
    out = {}
    for line in text.splitlines():
        if line and not line.startswith("#"):
            k, v = line.rsplit(" ", 1)
            out[k] = float(v)
    return out


def pick(m, name, moniker=None):
    for k, v in m.items():
        if k.split("{")[0] == name and (moniker is None or f'moniker="{moniker}"' in k):
            return v
    raise KeyError(name, moniker)


def main():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{srv.server_port}"
    with tempfile.TemporaryDirectory() as d:
        env = {"RPC_URLS": f"http://127.0.0.1:9/,{url}", "STATE_DIR": d, "BACKFILL": "10",
               "VALOPER": "upvaloper1qkrgkeyetaccwgrln27wgz8sm2evaltkrkdt6l"}
        e = exp.Exporter(env)
        e.cycle()
        m = metrics(e.text)
        print(e.text if "-v" in sys.argv else "", end="")
        checks = [
            ("exporter up", pick(m, "upside_exporter_up"), 1),
            ("fell back to the second RPC", int(f'upside_exporter_rpc_info{{url="{url}"}}' in e.text), 1),
            ("height", pick(m, "upside_chain_height"), 1010),
            ("supply", round(pick(m, "upside_supply_up")), 712851548),
            ("bonded", round(pick(m, "upside_staking_bonded_up")), 608871806),
            ("not bonded", round(pick(m, "upside_staking_not_bonded_up"), 2), 8290.34),
            ("community pool", round(pick(m, "upside_community_pool_up")), 27092321),
            ("validators", pick(m, "upside_validators_total"), 2),
            ("upside-1 stake", round(pick(m, "upside_validator_tokens_up", "upside-1")), 100000000),
            ("Sekoya commission (100% on mainnet)", pick(m, "upside_validator_commission_rate", "Sekoya Labs"), 1.0),
            ("Sekoya bonded", pick(m, "upside_validator_bonded", "Sekoya Labs"), 1),
            ("Sekoya self flag", int('self="1"' in [k for k in m if 'Sekoya' in k][0]), 1),
            # Blocks 1001..1010 read; their commits cover heights 1000..1009.
            ("Sekoya missed", pick(m, "upside_validator_missed_blocks_total", "Sekoya Labs"), 2),
            ("Sekoya signed", pick(m, "upside_validator_signed_blocks_total", "Sekoya Labs"), 8),
            ("upside-1 signed", pick(m, "upside_validator_signed_blocks_total", "upside-1"), 10),
            ("proposed adds up", pick(m, "upside_validator_proposed_blocks_total", "upside-1")
             + pick(m, "upside_validator_proposed_blocks_total", "Sekoya Labs"), 10),
            ("commission waiting", round(pick(m, "upside_own_commission_waiting_up")), 33220),
            ("self rewards waiting", round(pick(m, "upside_own_self_rewards_waiting_up"), 2), 28.89),
            ("operator balance", round(pick(m, "upside_own_operator_balance_up"), 2), 100.0),
            ("earned starts at what's waiting", round(pick(m, "upside_own_earned_up_total")), 33249),
            ("nothing withdrawn yet", pick(m, "upside_own_withdrawn_up_total"), 0),
            ("block time", pick(m, "upside_chain_block_time_seconds"), 6.0),
        ]
        # Second run, after a restart: 5 more blocks and a withdrawal.
        CHAIN["latest"], CHAIN["rewards_scale"] = 1015, 0
        e2 = exp.Exporter(env)
        e2.cycle()
        m2 = metrics(e2.text)
        checks += [
            ("counters survive restart", pick(m2, "upside_validator_signed_blocks_total", "upside-1"), 15),
            ("withdrawal counted", round(pick(m2, "upside_own_withdrawn_up_total")), 33249),
            ("earned keeps growing", round(pick(m2, "upside_own_earned_up_total")), 33249 + 12),
        ]
        # Not registered yet: the network side must keep working, earnings just stay empty.
        CHAIN["unregistered"] = True
        with tempfile.TemporaryDirectory() as d2:
            e3 = exp.Exporter({**env, "STATE_DIR": d2, "VALOPER": "upvaloper1xcgna8d88wzsl90wlrmn2c29l5se89drl3mruk"})
            e3.cycle()
            m3 = metrics(e3.text)
            checks += [("unregistered: exporter still up", pick(m3, "upside_exporter_up"), 1),
                       ("unregistered: network still read", pick(m3, "upside_validators_total"), 2),
                       ("unregistered: owner wallet still read", pick(m3, "upside_own_operator_balance_up"), 100),
                       ("unregistered: no rewards series", int("upside_own_commission_waiting_up" in e3.text
                                                               or "upside_own_earned_up_total" in e3.text), 0)]
        CHAIN["unregistered"] = False
        # Unit check: withdrawing only the commission leaves self-stake rewards counted once.
        st = exp.State(os.path.join(d, "unit.json"))
        D = exp.Decimal
        st.track_rewards({"commission": D(100), "self": D(10)})
        st.track_rewards({"commission": D(1), "self": D(11)})
        checks += [("partial withdrawal: earned", float(st.data["earned"]), 112),
                   ("partial withdrawal: withdrawn", float(st.data["withdrawn"]), 100)]
        bad = [(n, got, want) for n, got, want in checks if abs(float(got) - float(want)) > 1e-9]
        for n, got, want in checks:
            print(f"{'ok ' if (n, got, want) not in bad else 'BAD'} {n}: {got}" + ("" if (n, got, want) not in bad else f" (want {want})"))
        srv.shutdown()
        if bad:
            sys.exit(1)
        print(f"PASS: {len(checks)} checks")


if __name__ == "__main__":
    main()
