#!/usr/bin/env python3
"""Offline unit tests of tools/node_soak_check.py.

A fake node, a fake gnokey and a fake clock stand in for gnodev, so these
tests start no node, send no transaction and do not wait:

  python3 tools/node_soak_check_test.py
"""

import argparse
import collections
import json
import socket
import sys
import tempfile
import time
import types
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True  # leave no __pycache__ in the checkout
sys.path.insert(0, str(Path(__file__).resolve().parent))
import node_soak_check as soak  # noqa: E402

T0 = 1_800_000_000  # the chain time of block 1
MARKET = {
    "id": "m1", "no_id": "m1-no", "t_boot": T0 + 10, "window_ready_at": T0 + 10 + soak.WINDOW,
    "expected_offer_bps": 6100, "t_deposit": T0 + 12, "cooldown_end": T0 + 12 + soak.COOLDOWN,
    "claim_total": 30_500 + soak.BUDGET,
}
NO_OFFER = ["(0 int64)", '("0" string)']


class Halt(Exception):
    """Ends a phase at a chosen read, after the part a test checks."""


class Clock:
    """Wall time that moves only while the runner sleeps or a transaction is included."""

    def __init__(self):
        self.now = 0.0

    def time(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


def output(height, events="[]", error=None, tx_hash="dHg=", results=('("0" string)',), storage=()):
    """What the runner reads from gnokey for a transaction, failed when error is
    set: its stdout, then its stderr, which starts with the password prompt.
    results are the printed return values, and storage the lines that gnokey
    adds when the transaction changed a storage deposit."""
    lines = [] if error else list(results) + ["OK!"]
    lines += ["GAS WANTED: %d" % soak.GAS_WANTED, "GAS USED:   1000", "HEIGHT:     %d" % height] + list(storage)
    if events is not None:
        lines.append("EVENTS:     " + events)
    lines += ["INFO:       ", "TX HASH:    " + tx_hash, "Enter password."]
    if error:
        lines += ["--= Error =--", "Data: " + error]
    return "\n".join(lines) + "\n"


def typed_uint(value):
    """How gnokey prints a *uint256.Uint below 2^64 that a MsgCall returns."""
    return ("(&(struct{(array[(%d uint64),(0 uint64),(0 uint64),(0 uint64)] [4]uint64)} "
            "gno.land/p/onbloc/uint256/v0.Uint) *gno.land/p/onbloc/uint256/v0.Uint)" % value)


def strings(*values):
    """The printed results of a view that converts each value with String()."""
    return ['("%s" string)' % v for v in values]


# The shape of gnokey's output when its simulation of the payout's withdrawal ran out
# of gas: height 0, the simulation's storage and events, a suggested gas and an empty
# hash on stdout, then stderr. The storage and event values are placeholders.
OUT_OF_GAS = "\n".join([
    "GAS WANTED: 100000000",
    "GAS USED:   103604462",
    "HEIGHT:     0",
    "STORAGE DELTA:  1500 bytes",
    "STORAGE FEE:    150000ugnot",
    "TOTAL TX COST:  1150000ugnot",
    'EVENTS:     [{"type":"VaultWithdraw","attrs":[],"pkg_path":"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"}]',
    "INFO:       suggested gas-wanted (gas used + 5%): 108784686",
    "TX HASH:    ",
    "Enter password.",
    "--= Error =--",
    "Data: out of gas error",
    "Msg Traces:",
    "    0  maketx.go:387 - deliver transaction failed: log:gas used (103604462) exceeds tx's gas wanted "
    "(100000000) during operation: simulation",
    "--= /Error =--",
]) + "\n"


class FakeSoak(soak.Soak):
    """A Soak whose node makes a block every second of the fake clock.

    answers maps a text of a query to a function of the chain time that
    returns the printed results. on_read maps a view label to a function of
    the read count that returns an exception to raise instead, or None.
    outputs holds what gnokey prints for each transaction, as functions of
    the height that includes it."""

    def __init__(self, run_dir, clock):
        super().__init__(run_dir)
        self.clock = clock
        self.answers, self.on_read, self.on_status, self.outputs = {}, {}, None, []
        self.reads = collections.Counter()
        self.marks, self.lines = [], []
        self.balances = {soak.ROUTER: 140_500, soak.DEPLOYER: 10**12}
        self.keys = str(Path(run_dir) / "keys")

    def say(self, text):
        self.lines.append(text)

    def mark(self, status):
        self.marks.append(status)
        super().mark(status)

    def node_alive(self):
        return True

    def node_rss_kb(self):
        return 1

    def status(self):
        t = int(self.clock.now)
        if self.on_status:
            self.on_status(t)
        return t - T0 + 1, t

    def block_time(self, height):
        t = T0 + height - 1
        return t, soak.now_iso(t)

    def view(self, label, pkg, call, kinds):
        self.reads[label] += 1
        error = self.on_read.get(label, lambda n: None)(self.reads[label])
        if error:
            raise error
        return super().view(label, pkg, call, kinds)

    def abci(self, path, data=""):
        if path.startswith("bank/balances/"):
            return '"%dugnot"' % self.balances[path[len("bank/balances/"):]]
        t = int(self.clock.now)
        for text, answer in self.answers.items():
            if text in data:
                return "\n".join((["(%d int64)" % t] if "nowUnix()" in data else []) + answer(t))
        raise AssertionError("unexpected query " + data)

    def gnokey(self, cmd, **kwargs):
        assert cmd[:2] == ["gnokey", "maketx"], cmd
        self.clock.sleep(1)
        self.balances[soak.DEPLOYER] -= soak.FEE
        return types.SimpleNamespace(stdout=self.outputs.pop(0)(int(self.clock.now) - T0 + 1), stderr="")


class SoakTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.clock = Clock()
        fake_time = types.SimpleNamespace(time=self.clock.time, sleep=self.clock.sleep, strftime=time.strftime,
                                          gmtime=time.gmtime, strptime=time.strptime)
        patcher = mock.patch.object(soak, "time", fake_time)
        patcher.start()
        self.addCleanup(patcher.stop)

    def make(self, start):
        """A run whose setup passed, with the fake clock at start."""
        self.clock.now = float(start)
        (self.dir / "state.json").write_text(json.dumps({
            "port": 1, "node": {"pid": 1, "lstart": "", "block1_hash": "h"}, "market": dict(MARKET),
            "phases": {"setup": {"status": "passed", "checks": 37, "failures": 0}}}))
        return FakeSoak(self.dir, self.clock)

    def receipts(self, kind):
        lines = (self.dir / "receipts.jsonl").read_text().splitlines()
        return [r for r in map(json.loads, lines) if r["kind"] == kind]

    def checks(self, prefix):
        return [r["ok"] for r in self.receipts("check") if r["label"].startswith(prefix)]

    def saved(self, phase):
        return json.loads((self.dir / "state.json").read_text())["phases"][phase]

    def resume(self):
        """cmd_resume up to its node check, which it reaches only when every phase may run."""
        real_lock = soak.Soak.lock

        def lock(s):
            real_lock(s)
            self.addCleanup(s.lock_file.close)

        with mock.patch.object(soak.Soak, "lock", lock), \
                mock.patch.object(soak.Soak, "require_node", side_effect=Halt("resumable")):
            soak.cmd_resume(argparse.Namespace(dir=str(self.dir)))

    def maturity(self, start, near=lambda n: None):
        """The maturity phase from start up to the read after its check of the reads before the
        gate. near(n) may return an exception that the n-th read near the gate raises."""
        s = self.make(start)
        s.answers["GetLiquidityBreakdown"] = lambda t: NO_OFFER
        s.on_read["vault offer near the window"] = near
        s.on_read["vault offer once the window is ready"] = lambda n: Halt()
        with self.assertRaises(Halt):
            soak.run_phase(s, "maturity", soak.phase_maturity, 51)
        return [(r["label"], r["ok"]) for r in self.receipts("check")]

    def payout(self, start, left):
        """The payout phase from start up to the read after its check of the countdown."""
        s = self.make(start)
        s.answers["WithdrawCooldownRemaining"] = lambda t: ["(%d int64)" % left(MARKET["cooldown_end"] - t)]
        s.on_read["cooldown at its end"] = lambda n: Halt()
        with self.assertRaises(Halt):
            soak.run_phase(s, "payout", soak.phase_payout, 34)
        return s, [(r["label"], r["ok"]) for r in self.receipts("check")]


class ResumeTest(SoakTest):
    def test_wait_without_a_mismatch_stays_resumable(self):
        gate = MARKET["window_ready_at"]
        s = self.make(gate - 1000)
        s.answers["GetLiquidityBreakdown"] = lambda t: NO_OFFER

        def interrupt(t):
            if t >= gate - 60:
                raise KeyboardInterrupt

        s.on_status = interrupt
        with self.assertRaises(KeyboardInterrupt):
            soak.run_phase(s, "maturity", soak.phase_maturity, 51)
        self.assertGreater(s.reads["vault offer near the window"], 0)
        self.assertEqual((self.saved("maturity")["status"], s.marks), ("waiting", []))
        with self.assertRaisesRegex(Halt, "resumable"):
            self.resume()

    def test_offer_before_the_gate_ends_the_run(self):
        gate = MARKET["window_ready_at"]
        s = self.make(gate - 100)
        s.answers["GetLiquidityBreakdown"] = lambda t: ["(6100 int64)", '("1" string)'] if t < gate - 50 else NO_OFFER

        def interrupt(t):
            if t >= gate - 20:
                raise KeyboardInterrupt

        s.on_status = interrupt
        with self.assertRaises(KeyboardInterrupt):
            soak.run_phase(s, "maturity", soak.phase_maturity, 51)
        self.assertEqual(self.saved("maturity")["status"], "checking")
        with self.assertRaisesRegex(SystemExit, "phase maturity is checking"):
            self.resume()

    def test_mismatch_after_the_gate_ends_the_run(self):
        # The offer is missing at the gate, and the runner is interrupted while it reads the
        # offer again, before its first transaction: a resume must not run the checks again.
        s = self.make(MARKET["window_ready_at"] - 100)
        s.answers["GetLiquidityBreakdown"] = lambda t: NO_OFFER
        s.on_read["vault offer read again after the window"] = lambda n: KeyboardInterrupt()
        with self.assertRaises(KeyboardInterrupt):
            soak.run_phase(s, "maturity", soak.phase_maturity, 51)
        self.assertEqual(self.checks("vault offer price and shares"), [False])
        self.assertEqual((self.saved("maturity")["status"], s.marks), ("checking", ["checking"]))
        self.assertFalse(self.receipts("tx"))
        with self.assertRaisesRegex(SystemExit, "phase maturity is checking"):
            self.resume()

    def test_refusals_before_the_cooldown_end_pass(self):
        m = MARKET
        s = self.make(m["cooldown_end"] - soak.PRE_GATE - 30)
        left = soak.DEPOSIT - soak.VAULT_FILL
        s.answers.update({
            "WithdrawCooldownRemaining": lambda t: ["(%d int64)" % max(m["cooldown_end"] - t, 0)],
            "PositionOf": lambda t: ['("%d" string)' % left, '("0" string)', '("%d" string)' % m["claim_total"]],
            "shares.BalanceOf": lambda t: ['("%d" string)' % left],
        })
        s.outputs = [lambda h: output(h, error="router: WITHDRAWAL_TOO_SOON")] * 2
        with mock.patch.object(soak.subprocess, "run", s.gnokey):
            self.assertTrue(soak.run_phase(s, "before-cooldown-end", soak.phase_before_cooldown_end, 9))
        entry = self.saved("before-cooldown-end")
        self.assertEqual((entry["status"], entry["checks"], entry["failures"]), ("passed", 9, 0))
        self.assertEqual(s.marks, ["checking", "sending"])
        kinds = [r["kind"] for r in map(json.loads, (self.dir / "receipts.jsonl").read_text().splitlines())]
        self.assertLess(kinds.index("gate"), kinds.index("tx"))
        claim, withdrawal = self.receipts("tx")
        self.assertIn("-func ClaimProceeds", claim["command"])
        self.assertIn("maketx call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func WithdrawFromVault "
                      f"-args {m['id']} -args true -args {left} -args {soak.DEPLOYER}", withdrawal["command"])
        self.assertNotIn("-send", withdrawal["command"].split())

    def test_refusals_are_not_sent_within_a_minute_of_the_cooldown_end(self):
        s = self.make(MARKET["cooldown_end"] - 60)
        with mock.patch.object(soak.subprocess, "run", s.gnokey):
            self.assertFalse(soak.run_phase(s, "before-cooldown-end", soak.phase_before_cooldown_end, 9))
        entry = self.saved("before-cooldown-end")
        self.assertEqual((entry["status"], entry["checks"], entry["failures"]), ("failed", 1, 1))
        self.assertEqual(self.checks("the phase acts"), [False])
        self.assertFalse(self.receipts("tx"))


class ObservationTest(SoakTest):
    def test_offer_reads_before_the_gate_pass(self):
        [(label, ok)] = self.maturity(MARKET["window_ready_at"] - 400)
        self.assertTrue(ok, label)

    def test_offer_check_fails_without_a_read_before_the_gate(self):
        [(label, ok)] = self.maturity(MARKET["window_ready_at"] + 10)
        self.assertIn(" in 0 reads", label)
        self.assertFalse(ok)

    def test_countdown_reads_before_the_gate_pass(self):
        s, [(label, ok)] = self.payout(MARKET["cooldown_end"] - 400, lambda seconds: max(seconds, 0))
        self.assertTrue(ok, label)
        self.assertEqual(s.marks, ["checking"])

    def test_countdown_check_fails_without_a_read_before_the_gate(self):
        _, [(label, ok)] = self.payout(MARKET["cooldown_end"] + 10, lambda seconds: max(seconds, 0))
        self.assertIn(" in 0 reads", label)
        self.assertFalse(ok)

    def test_wrong_countdown_before_the_gate_fails(self):
        s, [(label, ok)] = self.payout(MARKET["cooldown_end"] - 400,
                                       lambda seconds: seconds + 1 if seconds == 100 else max(seconds, 0))
        self.assertFalse(ok)
        self.assertEqual(s.marks, ["checking", "checking"])


class ReadErrorTest(SoakTest):
    def test_read_that_does_not_reach_the_node_is_recorded_and_not_counted(self):
        refused = urllib.error.URLError(ConnectionRefusedError(61, "Connection refused"))
        [(label, ok)] = self.maturity(MARKET["window_ready_at"] - 400, lambda n: refused if n == 1 else None)
        self.assertTrue(ok, label)
        self.assertIn(" in 59 reads", label)
        [failed] = self.receipts("read-error")
        self.assertIn("URLError", failed["error"])
        self.assertEqual(self.receipts("gate")[0]["failed_reads"], 1)

    def test_check_fails_when_no_read_reaches_the_node(self):
        [(label, ok)] = self.maturity(MARKET["window_ready_at"] - 400, lambda n: ConnectionResetError(54, "reset"))
        self.assertIn(" in 0 reads", label)
        self.assertFalse(ok)
        self.assertEqual(self.receipts("gate")[0]["failed_reads"], len(self.receipts("read-error")))

    def test_unreadable_value_ends_the_run(self):
        s = self.make(MARKET["window_ready_at"] - 100)
        s.answers["GetLiquidityBreakdown"] = lambda t: ["(6100 int64)", "(garbage"]
        with self.assertRaisesRegex(ValueError, "cannot read value"):
            soak.run_phase(s, "maturity", soak.phase_maturity, 51)
        self.assertEqual(self.receipts("read-error"), [])
        self.assertEqual(self.saved("maturity")["status"], "checking")
        with self.assertRaisesRegex(SystemExit, "phase maturity is checking"):
            self.resume()


class EventsTest(SoakTest):
    FINALIZED = ('[{"type":"MarketFinalized","attrs":[{"key":"marketId","value":"m1"}],'
                 '"pkg_path":"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"},{"bytes_delta":12,"pkg_path":"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"}]')

    def send(self, printed, want="ok"):
        """One FinalizeMarket that gnokey reports with printed(height)."""
        s = self.make(T0 + 100)
        s.phase = "payout"
        s.state["phases"]["payout"] = {"status": "checking"}
        s.outputs = [printed]
        with mock.patch.object(soak.subprocess, "run", s.gnokey):
            try:
                return s, s.call("FinalizeMarket", "router", "FinalizeMarket", ["m1"], want=want)
            except soak.Stop:
                return s, None

    def test_events_are_read(self):
        s, r = self.send(lambda h: output(h, self.FINALIZED))
        self.assertEqual((s.checks, s.failures), (1, 0))
        self.assertEqual([e["type"] for e in r["events"]], ["MarketFinalized"])
        self.assertEqual(len(s.events(r, "MarketFinalized")), 1)

    def test_events_that_do_not_parse_fail_the_transaction(self):
        for events, error, want in [('[{"type":"MarketFinalized",', None, "ok"), (None, None, "ok"),
                                    ("null", None, "ok"), ('{"type":"MarketFinalized"}', None, "ok"),
                                    ('["MarketFinalized"]', None, "ok"),
                                    ("[", "router: nothing to claim", "nothing to claim")]:
            with self.subTest(events=events):
                s, r = self.send(lambda h: output(h, events, error), want)
                self.assertIsNone(r)
                self.assertEqual((s.checks, s.failures), (1, 1))
                receipt = self.receipts("tx")[-1]
                self.assertEqual((receipt["events"], receipt["events_line"]), (None, events))


class TransactionTest(SoakTest):
    def attempt(self, printed, want="ok", args=None, send=0):
        """One transaction that gnokey reports with printed(height): the receipt, or
        None when the transaction stopped the phase."""
        s = self.make(T0 + 100)
        s.phase = "payout"
        s.state["phases"]["payout"] = {"status": "checking"}
        s.outputs.append(printed)
        with mock.patch.object(soak.subprocess, "run", s.gnokey):
            try:
                return s, s.tx("test call", want, args or soak.withdrawal_args(s.market), send=send)
            except soak.Stop:
                return s, None

    def test_transactions_and_the_simulation_want_the_same_gas(self):
        s = self.make(T0 + 100)
        s.phase = "payout"
        s.state["phases"]["payout"] = {"status": "checking"}
        s.outputs = [output, lambda h: output(h, error="router: nothing to claim"), lambda h: output(0, tx_hash="")]
        with mock.patch.object(soak.subprocess, "run", s.gnokey):
            s.tx("withdrawal", "ok", soak.withdrawal_args(s.market))
            s.call("claim", "router", "ClaimProceeds", ["m1", soak.DEPLOYER], want="nothing to claim")
            s.simulate(soak.withdrawal_args(s.market))
        commands = [r["command"].split() for r in self.receipts("tx") + self.receipts("simulation")]
        self.assertEqual([c[c.index("-gas-wanted") + 1] for c in commands], ["200000000"] * 3)

    def test_out_of_gas_simulation_cannot_verify_inclusion(self):
        s, r = self.attempt(lambda h: OUT_OF_GAS)
        self.assertIsNone(r)
        self.assertEqual((s.checks, s.failures), (1, 1))
        self.assertEqual(self.receipts("tx"), [])
        [attempt] = self.receipts("tx-not-included")
        self.assertEqual(attempt["output"], OUT_OF_GAS)
        self.assertFalse({"height", "hash", "cost", "gas_used", "storage_fee", "events"} & attempt.keys())
        self.assertIn("   MISMATCH test call: cannot verify inclusion (height 0, no hash)", s.lines)

    def test_height_zero_or_no_hash_never_counts(self):
        _, r = self.attempt(output)
        self.assertEqual(r["hash"], "dHg=")
        paid = soak.call_args("router", "FundBudget", ["m1", 1000])
        for want, printed, args, send in [
                ("ok", lambda h: output(0, tx_hash=""), None, 0),
                # The old pattern read "Enter password." on the next line as the hash.
                ("ok", lambda h: output(h, tx_hash=""), paid, 1000),
                ("ok", lambda h: output(0), None, 0),
                ("WITHDRAWAL_TOO_SOON", lambda h: output(0, error="router: WITHDRAWAL_TOO_SOON", tx_hash=""), None, 0)]:
            with self.subTest(want=want, output=printed(7)):
                s, r = self.attempt(printed, want, args, send=send)
                self.assertIsNone(r)
                self.assertEqual((s.checks, s.failures), (1, 1))
        self.assertEqual(len(self.receipts("tx")), 1)
        self.assertEqual(len(self.receipts("tx-not-included")), 4)


class PayoutTest(SoakTest):
    # Simulated storage at 100 ugnot per byte: the withdrawal pays a storage
    # deposit, and the claim, which clears the position, gets a refund.
    STORED, FREED = 12_000, 30_000
    L_YES = str(soak.DEPOSIT * soak.F * 3600)  # the YES score that the maturity phase saved

    def run_payout(self, close_event=True, clear_score=True, withdrawal_lines=None):
        """phase_payout from 400 s before the cooldown ends, on a fake router whose
        views follow each transaction: the withdrawal leaves the collateral pending
        and the claim pays it. withdrawal_lines replace the two returned values that
        gnokey prints. Returns the run and whether the phase passed."""
        m = MARKET
        left, total = soak.DEPOSIT - soak.VAULT_FILL, m["claim_total"]
        s = self.make(m["cooldown_end"] - 400)
        s.market.update(l_yes=self.L_YES, router_before=s.balances[soak.ROUTER] - total)
        held = 70_000  # the signer's YES shares from its buys
        router_yes, router_no, signer_yes = ['BalanceOf(address("%s"), "%s")' % key for key in [
            (soak.ROUTER, m["id"]), (soak.ROUTER, m["no_id"]), (soak.DEPLOYER, m["id"])]]
        views = {"PositionOf": strings(left, 0, total), "PreviewVaultWithdrawal": strings(left, 0),
                 "RewardOf": strings(soak.BUDGET, 0), "GetUserFullPosition": strings(total),
                 "VaultState": strings(left, 0, 0), "HasYesDeposit": ["(true bool)"],
                 "ScoreOf": strings(self.L_YES, 0), router_yes: strings(left), router_no: strings(0),
                 signer_yes: strings(held)}
        s.answers = {name: lambda t, name=name: views[name] for name in views}
        s.answers["WithdrawCooldownRemaining"] = lambda t: ["(%d int64)" % max(m["cooldown_end"] - t, 0)]

        def event(kind, **attrs):
            return {"type": kind, "attrs": [{"key": k, "value": str(v)} for k, v in attrs.items()],
                    "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"}

        def paid(height, storage, results, events):
            """A successful call that also moves storage ugnot of the signer into the
            storage deposit, or out of it when negative."""
            s.balances[soak.DEPLOYER] -= storage
            return output(height, json.dumps(events), results=results, storage=[
                "STORAGE DELTA:  %d bytes" % (storage // 100),
                "STORAGE FEE:    %dugnot" % storage if storage > 0 else "STORAGE REFUND: %dugnot" % -storage,
                "TOTAL TX COST:  %dugnot" % (soak.FEE + storage)])

        def withdrawal(height):
            views.update({"VaultState": strings(0, 0, 0), "HasYesDeposit": ["(false bool)"],
                          "PositionOf": strings(0, 0, total), router_yes: strings(0),
                          signer_yes: strings(held + left)})
            return paid(height, self.STORED, withdrawal_lines or [typed_uint(left), typed_uint(total)],
                        [event("VaultWithdraw", marketId=m["id"], user=soak.DEPLOYER)])

        def claim(height):
            s.balances[soak.ROUTER] -= total
            s.balances[soak.DEPLOYER] += total
            views.update({"PositionOf": strings(0, 0, 0), "RewardOf": strings(0, 0)})
            if clear_score:
                views["ScoreOf"] = strings(0, 0)
            events = [event("ProceedsClaimed", marketId=m["id"], user=soak.DEPLOYER, amount=total)]
            if close_event:
                events.append(event("VaultPositionClosed", marketId=m["id"], user=soak.DEPLOYER,
                                    yesScore=self.L_YES, noScore=0))
            return paid(height, -self.FREED, [typed_uint(total)], events)

        s.outputs = [withdrawal, claim, lambda h: output(h, error="router: nothing to claim"),
                     lambda h: output(h, error="router: no vault position"), output]
        with mock.patch.object(soak.subprocess, "run", s.gnokey):
            return s, soak.run_phase(s, "payout", soak.phase_payout, 34)

    def test_payout_passes_all_its_checks(self):
        s, passed = self.run_payout()
        self.assertTrue(passed, [line for line in s.lines if "MISMATCH" in line])
        entry = self.saved("payout")
        self.assertEqual((entry["status"], entry["checks"], entry["failures"]), ("passed", 34, 0))
        txs = self.receipts("tx")
        self.assertEqual([(r["want"], r["succeeded"]) for r in txs], [
            ("ok", True), ("ok", True), ("nothing to claim", False), ("no vault position", False), ("ok", True)])
        withdrawal, claim = txs[:2]
        self.assertIn("gnokey maketx call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func WithdrawFromVault -args m1 "
                      f"-args true -args 50000 -args {soak.DEPLOYER} -home ", withdrawal["command"])
        self.assertEqual(withdrawal["results"], ["50000", "120500"])
        self.assertEqual([(r["storage_fee"], r["storage_refund"], r["cost"]) for r in [withdrawal, claim]],
                         [(self.STORED, 0, soak.FEE + self.STORED), (0, self.FREED, soak.FEE - self.FREED)])

    def test_a_missed_close_event_a_kept_score_or_a_printed_result_fails_its_check(self):
        for change, label in [({"close_event": False}, "VaultPositionClosed after the claim"),
                              ({"clear_score": False}, "no stored score after collection"),
                              # What the earlier MsgRun withdrawal printed is not a returned value.
                              ({"withdrawal_lines": ["50000 120500"]},
                               "withdrawal output: shares and collateral moved to pending")]:
            with self.subTest(label):
                s, passed = self.run_payout(**change)
                self.assertFalse(passed)
                self.assertEqual((self.saved("payout")["status"], s.checks, s.failures), ("failed", 34, 1))
                [mismatch] = [line for line in s.lines if "MISMATCH" in line]
                self.assertTrue(mismatch.startswith("   MISMATCH %s: got " % label), mismatch)


class StartTest(SoakTest):
    def start(self, port):
        """cmd_start for DIR/run, as a process that exits afterwards and so releases its lock."""
        locks = []
        real_lock = soak.Soak.lock

        def lock(s):
            real_lock(s)
            locks.append(s.lock_file)

        try:
            with mock.patch.object(soak.Soak, "lock", lock), mock.patch.object(soak.Soak, "say", lambda s, text: None), \
                    mock.patch.object(soak.shutil, "which", lambda name: "/usr/bin/" + name), \
                    mock.patch.dict(soak.os.environ, {"GNOROOT": str(self.dir)}):
                soak.cmd_start(argparse.Namespace(dir=str(self.dir / "run"), port=port))
        finally:
            for f in locks:
                f.close()

    def test_start_retries_after_its_port_was_in_use(self):
        busy = socket.socket()
        self.addCleanup(busy.close)
        busy.bind(("127.0.0.1", 0))
        busy.listen()
        port = busy.getsockname()[1]
        for _ in range(2):
            with self.assertRaisesRegex(SystemExit, "port %d is already in use" % port):
                self.start(port)
        self.assertEqual([p.name for p in (self.dir / "run").iterdir()], ["runner.lock"])

    def test_start_refuses_a_directory_that_holds_a_run(self):
        run = self.dir / "run"
        run.mkdir()
        (run / "runner.lock").touch()
        (run / "state.json").write_text("{}")
        with self.assertRaisesRegex(SystemExit, "already holds a run"):
            self.start(1)


if __name__ == "__main__":
    unittest.main()
