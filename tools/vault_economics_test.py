#!/usr/bin/env python3
"""Validation suite of tools/vault_economics.py. It needs no network.

    python3 tools/vault_economics_test.py

It checks the router and pool arithmetic that the replay mirrors, the vault
window ring against an exact scan of every pool state, the observations and
window selection, the invoice and depth rule of every replayed vault fill,
and that the baseline config replays to the committed results. All trade
observations used by the replay are committed alongside the baseline.
"""
import json
import random
import sys
import unittest
from datetime import datetime, timezone
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import vault_economics as ve  # noqa: E402

BPS = ve.BPS


class RouterArithmetic(unittest.TestCase):
    def test_spread_and_buy_price(self):
        # spreadFor and buyPrice of r/gaze/router/router.gno, computed by hand.
        self.assertEqual(ve.spread_for(5000), 100)
        self.assertEqual(ve.spread_for(6200), 196)
        self.assertEqual(ve.spread_for(3800), 196)
        self.assertEqual(ve.spread_for(0), 500)
        self.assertEqual(ve.spread_for(BPS), 500)
        self.assertEqual(ve.buy_price(5000), 5050)
        self.assertEqual(ve.buy_price(6200), 6298)
        self.assertEqual(ve.buy_price(9800), BPS)
        self.assertEqual(ve.invoice_for(3, 3333), 1)
        self.assertEqual(ve.invoice_for(0, 3333), 0)

    def test_invoice_rounds_up_and_fits_the_collateral(self):
        rng = random.Random(7)
        for _ in range(20000):
            price = rng.randint(1, BPS)
            collateral = rng.randint(1, 10**12)
            shares = ve.shares_for(collateral, price)
            cost = ve.invoice_for(shares, price)
            self.assertLessEqual(cost, collateral)
            self.assertGreaterEqual(cost * BPS, shares * price)
            self.assertLess((cost - 1) * BPS, shares * price)
            self.assertGreater(ve.invoice_for(shares + 1, price), collateral)


class PoolArithmetic(unittest.TestCase):
    def test_window_state_rounds_the_probability_both_ways(self):
        self.assertEqual(ve.window_state(1, 3), (7500, 7500, 1))
        self.assertEqual(ve.window_state(2, 1), (3333, 3334, 1))
        self.assertEqual(ve.window_state(5, 5), (5000, 5000, 5))

    def test_default_fee(self):
        # DefaultConfig after the bootstrap window: 10 bps, quadratic skew up to
        # 80 bps from a 4,000 bps skew, and 20 bps of asymmetry at the extremes.
        self.assertEqual(ve.default_fee(1, 1), 10)
        self.assertEqual(ve.default_fee(*ve.reserves_at(10**20, 6200)), 21)
        self.assertEqual(ve.default_fee(*ve.reserves_at(10**20, 9000)), 106)
        self.assertEqual(ve.default_fee(*ve.reserves_at(10**20, 1000)), 106)

    def test_reserves_take_the_exact_mark(self):
        for k in (10**18, 25 * 10**17, 4 * 10**20):
            for mark in range(50, BPS, 50):
                y, n = ve.reserves_at(k, mark)
                self.assertEqual(ve.window_state(y, n)[:2], (mark, mark))
                self.assertLessEqual(y * n, k)
                self.assertGreater(y * n, k * (1 - 1e-6))

    def test_amm_buy(self):
        pool = ve.Pool(2_500_000_000**2, 6000, 0, 1800)
        y, n = pool.y, pool.n
        shares, y_yes, n_yes = pool.buy(100_000_000, True)
        self.assertGreater(shares, 100_000_000)
        self.assertEqual(n_yes, n + 100_000_000)
        self.assertEqual(shares - 100_000_000, y - y_yes)
        self.assertGreaterEqual(y_yes * n_yes, y * n)
        self.assertGreater(ve.yes_bps(y_yes, n_yes), 6000)
        shares, y_no, n_no = pool.buy(100_000_000, False)
        self.assertEqual(y_no, y + 100_000_000)
        self.assertLess(ve.yes_bps(y_no, n_no), 6000)
        self.assertIsNone(pool.buy(10_000_000_000, True))


def exact(history, start, now):
    """(high, low, depth) over every state held at some time in [start, now].
    history lists (time, state) in order; a state is held from its time until
    the next entry's time, both included, so states of one second count."""
    high, low, depth = -1, BPS + 1, None
    for i, (t, state) in enumerate(history):
        if t > now:
            break
        until = history[i + 1][0] if i + 1 < len(history) and history[i + 1][0] <= now else now
        if until < start:
            continue
        lo, hi, d = state
        high, low = max(high, hi), min(low, lo)
        depth = d if depth is None else min(depth, d)
    return high, low, depth


class WindowRing(unittest.TestCase):
    def test_readiness(self):
        ring = ve.Window(1800)
        ring.restart((5000, 5000, 10), 100)
        self.assertFalse(ring.read((5000, 5000, 10), 1899)[3])
        self.assertTrue(ring.read((5000, 5000, 10), 1900)[3])

    def test_ring_bounds_every_state_of_the_window(self):
        rng = random.Random(11)
        for case in range(60):
            seconds = rng.choice([300, 900, 1800, 3600, 7200])
            interval = seconds // 12
            states = [ve.window_state(rng.randint(1, 10**6), rng.randint(1, 10**6)) for _ in range(6)]
            t = rng.choice([0, rng.randint(0, 2**34)])
            current = rng.choice(states)
            ring = ve.Window(seconds)
            ring.restart(current, t)
            start, history = t, [(t, current)]
            for _ in range(300):
                if rng.random() < 0.7:
                    new = rng.choice(states)
                    ring.observe(current, t)
                    ring.observe(new, t)
                    history.append((t, new))
                    current = new
                high, low, depth, ready = ring.read(current, t)
                self.assertEqual(ready, t - start >= seconds)
                if ready:
                    ex = exact(history, t - seconds, t)
                    self.assertGreaterEqual(high, ex[0])
                    self.assertLessEqual(low, ex[1])
                    self.assertLessEqual(depth, ex[2])
                    # Nothing older than one interval before the window.
                    loose = exact(history, t - seconds - interval + 1, t)
                    self.assertLessEqual(high, loose[0])
                    self.assertGreaterEqual(low, loose[1])
                    self.assertGreaterEqual(depth, loose[2])
                t += rng.choice([0, 0, 1, rng.randint(1, interval), rng.randint(interval, 2 * seconds),
                                 rng.randint(0, 5 * seconds)])


class Fixture(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = json.loads(ve.CONFIG.read_text())
        cls.windows = ve.load_windows(cls.config)
        cls.rows = json.loads((ve.DATA / cls.config["fixture"]).read_text())["rows"]

    def test_vwap_and_complete_observations(self):
        for t, price, shares, collateral in self.rows:
            self.assertEqual(t % 60, 0)
            self.assertTrue(0 < collateral < shares)
            q, remainder = divmod(collateral * BPS, shares)
            self.assertEqual(price, q + (2 * remainder >= shares))
        # All observations are used exactly once; the overnight gap is not traded.
        self.assertEqual(self.windows["quiet"]["rows"] + self.windows["volatile"]["rows"], self.rows)

    def test_windows_cover_the_warmup_and_the_markout(self):
        rule = self.config["replay"]
        for window in self.windows.values():
            self.assertEqual(window["end"] - window["start"], rule["duration_s"])
            first = window["start"] - rule["warmup_s"]
            last = window["end"] + rule["markout_s"]
            self.assertEqual([r[0] for r in window["rows"]], list(range(first, last + 1, 60)))

    def test_selection_uses_replay_minutes_only(self):
        expected = {"quiet": (5, 7, 40, 95.0), "volatile": (6, 0, 19, 499.4)}
        for name, (day, hour, minute, vol) in expected.items():
            window = self.windows[name]
            start = datetime(2024, 11, day, hour, minute, tzinfo=timezone.utc)
            self.assertEqual(window["start"], start.timestamp())
            self.assertEqual(round(window["realized_vol_bps"], 1), vol)

    def test_wrong_token_or_digest_fails(self):
        for key in ("fixture_sha256", "yes_token_id"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                ve.load_windows(dict(self.config, **{key: "0"}))

    def test_missing_duplicate_and_invalid_minutes_fail(self):
        rule = self.config["replay"]
        t, price, shares, collateral = self.rows[1]
        for bad in ([], [self.rows[0]], [[t + 1, price, shares, collateral]],
                    [[t, price + 1, shares, collateral]], [[t, price, 0, collateral]],
                    [[t, price, shares, float(collateral)]]):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                ve.select_windows(self.rows[:1] + bad + self.rows[2:], rule)
        with self.assertRaises(ValueError):
            ve.Series([self.rows[0], self.rows[2]])

    def test_marks_are_known_only_at_minute_end(self):
        series = ve.Series([[60, 5000], [120, 6000], [180, 7000]])
        self.assertEqual(series.at(119), 5000)
        self.assertEqual(series.at(120), 6000)
        self.assertEqual(series.twap(150, 60), 5500)
        self.assertEqual(series.twap(180, 60), 6000)
        for outside in (59, 181):
            with self.assertRaises(ValueError):
                series.at(outside)


class Replay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = json.loads(ve.CONFIG.read_text())
        cls.windows = ve.load_windows(cls.config)
        cls.series = {name: ve.Series(w["rows"]) for name, w in cls.windows.items()}

    def test_config_fits_the_fixture(self):
        rule = self.config["replay"]
        self.assertGreaterEqual(rule["warmup_s"], ve.REFERENCE_TWAP_S)
        for group in self.config["groups"]:
            for name in group["designs"]:
                seconds = self.config["designs"][name]["window_s"]
                self.assertLessEqual(seconds + max(group["lag_s"]), rule["warmup_s"])

    def test_order_flow_is_deterministic(self):
        flow = self.config["flows"]["baseline"]
        w = self.windows["quiet"]
        orders = ve.order_flow(0, w["start"], w["end"], flow)
        self.assertEqual(orders, ve.order_flow(0, w["start"], w["end"], flow))
        self.assertNotEqual(orders, ve.order_flow(1, w["start"], w["end"], flow))
        yes = total = 0
        # A single hour has few arrivals. Check the configured side mix over
        # a larger sample, without changing any seeds used for the baseline.
        for seed in range(200):
            orders = ve.order_flow(seed, w["start"], w["end"], flow)
            for prev, order in zip(orders, orders[1:]):
                self.assertGreater(order[0], prev[0])
            for t, is_yes, size in orders:
                self.assertTrue(w["start"] <= t < w["end"])
                self.assertTrue(flow["size_min"] <= size <= flow["size_max"])
                yes += is_yes
                total += 1
        self.assertTrue(0.45 < yes / total < 0.55)

    def test_pool_follows_the_observed_trade_marks(self):
        for series in self.series.values():
            pool = ve.Pool(self.config["pools"]["thin"]["liquidity"] ** 2, series.prices[0], series.t[0], 1800)
            for t, mark in zip(series.t[1:], series.prices[1:]):
                pool.arbitrage(mark, t)
                self.assertEqual(ve.window_state(pool.y, pool.n)[:2], (mark, mark))

    def check_run(self, window, pool_cfg, design, behavior, refill_s, seed, flow="baseline", lag_s=0):
        """Replays one case and checks every order and the per-side accounting."""
        w = self.windows[window]
        series = self.series[window]
        log = []
        m = ve.replay(series, w["start"], w["end"], pool_cfg, design, behavior, refill_s,
                      self.config["flows"][flow], seed, self.config["replay"]["markout_s"], lag_s=lag_s, log=log)
        self.assertEqual(m["collateral"], m["vault_collateral"] + m["amm_collateral"] + m["unrouted_collateral"])
        self.assertEqual(m["sold"], m["vault_shares"])
        self.assertEqual(m["orders"], len(log))
        if not refill_s:
            self.assertEqual(m["deposited"], 0)
        for prev, record in zip(log, log[1:]):
            self.assertGreaterEqual(record["t"], prev["t"])
        end = series.at(w["end"])
        for side in (True, False):
            name = "yes" if side else "no"
            fills = [r for r in log if r["yes"] == side and r["fill"]]
            end_mark = end if side else BPS - end
            self.assertEqual(m[f"{name}_receipts"], sum(r["cost"] for r in fills))
            self.assertEqual(m[f"{name}_sold"], sum(r["fill"] for r in fills))
            self.assertEqual(m[f"{name}_premium_at_sale_bps"], sum(r["cost"] * BPS - r["fill"] * r["mark"] for r in fills))
            self.assertEqual(m[f"{name}_sale_to_end_bps"], sum(r["fill"] * (r["mark"] - end_mark) for r in fills))
            self.assertEqual(m[f"{name}_vs_hold_bps"], m[f"{name}_premium_at_sale_bps"] + m[f"{name}_sale_to_end_bps"]
                             + m[f"{name}_refill_to_end_bps"])
            if not refill_s:
                self.assertEqual(m[f"{name}_refill_to_end_bps"], 0)
        whole = design["depth"] != "none" and not design.get("partial")
        for r in log:
            observed = series.at(r["t"])
            self.assertEqual(r["mark"], observed if r["yes"] else BPS - observed)
            high, low, depth, ready = r["window"]
            self.assertTrue(ready)
            self.assertLessEqual(r["inventory_before"], pool_cfg["inventory"])
            sellable = r["inventory_before"] - 1
            if design["depth"] == "spot":
                depth = None
            if r["reason"] == "depth" and depth is not None:
                self.assertEqual(r["available"], 0)
                self.assertLess(depth * BPS // design["depth_bps"], sellable if whole else 1)
            if r["reason"] == "turnover":
                self.assertGreaterEqual(r["recent_before"], depth)
            if not r["available"]:
                self.assertEqual(r["fill"], 0)
                continue
            self.assertLessEqual(r["price"], BPS)
            self.assertLessEqual(r["available"], sellable)
            if r["reason"] is None:
                self.assertEqual(r["available"], sellable)
            if depth is not None and design["depth"] != "none":
                self.assertLessEqual(r["available"] * design["depth_bps"], depth * BPS)
                if whole:
                    self.assertGreaterEqual(depth * BPS, sellable * design["depth_bps"])
            if design.get("turnover_allowance"):
                self.assertLessEqual(r["available"] + r["recent_before"], depth)
            if design["price"] == "high":
                self.assertEqual(r["price"], ve.buy_price(high if r["yes"] else BPS - low))
                if lag_s == 0:
                    # The pool takes every mark at once, so its window holds the mark.
                    self.assertGreaterEqual(r["price"], min(r["mark"] + 50, BPS))
            if r["fill"]:
                self.assertEqual(r["fill"], min(ve.shares_for(r["collateral"], r["price"]), r["available"]))
                self.assertEqual(r["cost"], ve.invoice_for(r["fill"], r["price"]))
                self.assertLessEqual(r["cost"], r["collateral"])
                self.assertGreaterEqual(r["cost"] * BPS, r["fill"] * r["price"])
        return m, log

    def test_fills_follow_the_invoice_and_depth_rules(self):
        designs = self.config["designs"]
        for window in self.windows:
            for pool in self.config["pools"].values():
                for name in designs:
                    for behavior in ("router", "compare"):
                        with self.subTest(window=window, pool=pool, design=name, behavior=behavior):
                            self.check_run(window, pool, designs[name], behavior, 0, 0)
        for refill_s in (900, 1800):
            self.check_run("volatile", self.config["pools"]["thin"], designs["d7"], "router", refill_s, 1)
        for lag_s in (60, 300):
            self.check_run("volatile", self.config["pools"]["liquid"], designs["d7"], "router", 1800, 2, lag_s=lag_s)

    def test_stress_case_exercises_partial_depth_and_the_allowance(self):
        designs, pools = self.config["designs"], self.config["pools"]
        m, log = self.check_run("volatile", pools["thin_large"], designs["d7_partial_turnover"], "router", 300, 0,
                                flow="stress")
        self.assertGreater(m["no_offer_turnover"], 0)
        self.assertTrue(any(r["reason"] == "capped" and r["available"] == r["window"][2] for r in log))
        self.assertLessEqual(m["peak_recent_sales_over_depth"], 1)
        m, _ = self.check_run("volatile", pools["thin_large"], designs["d7_partial"], "router", 300, 0, flow="stress")
        self.assertGreater(m["peak_recent_sales_over_depth"], 1)
        m, _ = self.check_run("volatile", pools["thin_large"], designs["d7"], "router", 300, 0, flow="stress")
        self.assertEqual(m["vault_orders"], 0)

    def test_lag_moves_the_window_off_the_mark(self):
        # A synthetic mark that steps from 50 to 60 percent, a pool too deep for
        # the orders to move it, and a vault too large to sell out.
        rows = [[t, 5000 if t < 9000 else 6000] for t in range(0, 12601, 60)]
        series = ve.Series(rows)
        pool = {"liquidity": 10**15, "inventory": 10**13}
        flow = dict(self.config["flows"]["baseline"], mean_interarrival_s=20)
        for lag_s in (0, 300):
            log = []
            ve.replay(series, 7200, 10800, pool, self.config["designs"]["d7"], "router", 0, flow, 0, 0,
                      lag_s=lag_s, log=log)
            for r in log:
                self.assertLessEqual(abs(r["pool_bps"] - series.at(r["t"] - lag_s)), 1)
            below = [r for r in log if r["fill"] and r["price"] < r["mark"]]
            if lag_s == 0:
                self.assertEqual(below, [])
            else:
                self.assertTrue(below)
                self.assertTrue(all(9000 <= r["t"] < 9000 + lag_s and r["yes"] for r in below))

    def test_baseline_replays_to_the_committed_results(self):
        results = ve.run_config(self.config, self.windows)
        self.assertEqual(ve.canonical(results), ve.RESULTS.read_text())


if __name__ == "__main__":
    unittest.main()
