#!/usr/bin/env python3
"""Historical replay of the vault sale rule of docs/VAULT-SPEC.md D7.

The analysis and its results are in docs/VAULT-ECONOMICS.md. The replay
separates what was measured from what is modeled:

  observed  Polymarket YES trades on Polygon, aggregated by UTC minute.
            Each mark is the last completed minute's volume-weighted price,
            not a bid, ask, midpoint or price available for a new trade.
  modeled   NO at the complement of that mark; a Gaze pool that arbitrage
            moves to the YES mark immediately or after a fixed lag; Gaze
            spreads, depth, vault inventory and refills, the arrival times,
            sides and sizes of buy orders and the buyers' routing choices.

Besides the D7 rule, the replay runs TWAP and spot prices, other window
lengths, other depth checks, a partial offer, a rolling per-side turnover
allowance and refills. It compares each vault side with holding its inventory
to the end of the window.

The router and pool rules are mirrored from r/gaze/router/router.gno
(spreadFor, buyPrice, sharesForCollateral, invoiceFor, quoteVaultBuy and the
buy route), r/gaze/router/price.gno (vaultOffer), p/gaze/amm/pool.gno (the
vault window ring, windowState and the YES probability) and p/gaze/feehook
(DefaultConfig after the bootstrap window, AmountOutExactIn and the price
impact limit). The replay is deterministic: order flow comes from SHA-256 of
the seed, so a config and a fixture always give the same results.

Commands, from the repository root:
    python3 tools/vault_economics.py run              # baseline config, prints tables
    python3 tools/vault_economics.py run --check      # compare with the committed results
    python3 tools/vault_economics.py run --write      # rewrite the committed results
    python3 tools/vault_economics_test.py             # validation suite (no network)
"""
import argparse
import bisect
import collections
import hashlib
import itertools
import json
import math
import sys
from pathlib import Path

DATA = Path(__file__).resolve().parent / "vault_economics"
CONFIG = DATA / "baseline.json"
RESULTS = DATA / "baseline_results.json"

BPS = 10_000

# Router rules, r/gaze/router/router.gno.
MIN_SPREAD_BPS = 100
MAX_SPREAD_BPS = 500


def spread_for(price):
    """spreadFor: 100 bps at even odds, widening linearly to 500 bps."""
    spread = MIN_SPREAD_BPS + abs(price - 5000) * (MAX_SPREAD_BPS - MIN_SPREAD_BPS) // 5000
    return min(max(spread, MIN_SPREAD_BPS), MAX_SPREAD_BPS)


def buy_price(price):
    """buyPrice: the side's price plus half the spread, capped at par."""
    return min(price + spread_for(price) // 2, BPS)


def shares_for(collateral, price):
    """sharesForCollateral: whole shares at a price, rounded down."""
    return collateral * BPS // price


def invoice_for(shares, price):
    """invoiceFor: the collateral for whole shares at a price, rounded up."""
    return -(-shares * price // BPS)


# Reference TWAP of the completed-minute trade marks, not a single 30-minute VWAP.
REFERENCE_TWAP_S = 1800

# The rolling period of the per-side turnover allowance and of the peak sales
# measure: the D7 window.
TURNOVER_WINDOW_S = 1800

# Base units of collateral per unit in the per-side report.
UNIT = 1_000_000

# Pool rules, p/gaze/amm/pool.gno and p/gaze/feehook.
PROBABILITY_SCALE = 10**18
WINDOW_SLOTS = 13
MAX_PRICE_IMPACT_BPS = 1200


def yes_bps(y, n):
    """ProbabilityBps: the NO reserve over both reserves, rounded down."""
    return n * BPS // (y + n)


def window_state(y, n):
    """windowState for YES: the YES probability rounded down and up, and the smaller reserve."""
    q, rem = divmod(n * BPS, y + n)
    return q, q + (rem != 0), min(y, n)


def amount_out(amount_in, r_in, r_out, fee):
    """AmountOutExactIn: a constant product swap with the fee taken from the input."""
    in_with_fee = amount_in * (BPS - fee) // BPS
    return in_with_fee * r_out // (r_in + in_with_fee)


def default_fee(y, n):
    """ComputeFee of DefaultConfig after its 48-hour bootstrap window and outside
    the close window: the minimum fee, the quadratic skew fee and the asymmetric
    fee, capped at 300 bps."""
    skew = abs(yes_bps(y, n) - 5000)
    if skew >= 4000:
        skew_fee = 80
    else:
        ratio = skew * BPS // 4000
        skew_fee = 80 * ratio * ratio // (BPS * BPS)
    return min(10 + skew_fee + 20 * skew // 5000, 300)


def reserves_at(k, mark):
    """Reserves (y, n) whose YES probability is exactly mark and whose product is about k."""
    g = math.gcd(mark, BPS - mark)
    a, b = mark // g, (BPS - mark) // g
    s = max(1, math.isqrt(k // (a * b)))
    return b * s, a * s


class Window:
    """The vault window of pool.gno for a length of twelve intervals: a ring of
    13 slots, each the interval index, the highest and lowest YES probability
    and the least reserve of the states the pool held in that interval."""

    def __init__(self, seconds):
        if seconds % (WINDOW_SLOTS - 1):
            raise ValueError("a window is twelve whole intervals")
        self.seconds = seconds
        self.interval = seconds // (WINDOW_SLOTS - 1)
        self.slots = [None] * WINDOW_SLOTS
        self.start = None

    def restart(self, state, now):
        self.slots = [None] * WINDOW_SLOTS
        self.start = now
        self.observe(state, now)

    def observe(self, state, now):
        low, high, depth = state
        index = now // self.interval
        at = index % WINDOW_SLOTS
        slot = self.slots[at]
        if slot is None or slot[0] != index:
            self.slots[at] = [index, high, low, depth]
            return
        slot[1] = max(slot[1], high)
        slot[2] = min(slot[2], low)
        slot[3] = min(slot[3], depth)

    def read(self, current, now):
        """(YES high, YES low, depth, ready) over the window ending at now, the current state included."""
        if self.start is None or now - self.start < self.seconds:
            return BPS, 0, 0, False
        low, high, depth = current
        first = now // self.interval - (WINDOW_SLOTS - 1)
        for slot in self.slots:
            if slot is None or slot[0] < first:
                continue
            high = max(high, slot[1])
            low = min(low, slot[2])
            depth = min(depth, slot[3])
        return high, low, depth, True


class Pool:
    """A YES/NO constant product pool with the vault window and the YES accumulator."""

    def __init__(self, k, mark, now, window_seconds):
        self.k = k
        self.y, self.n = reserves_at(k, mark)
        self.window = Window(window_seconds)
        self.window.restart(window_state(self.y, self.n), now)
        self.t = now
        self.cumulative = 0
        self.prob = self.n * PROBABILITY_SCALE // (self.y + self.n)
        self.mark_times = [now]
        self.marks = [(0, self.prob)]

    def update(self, y, n, now):
        """Replace the reserves at now. The window takes the states before and after."""
        if now < self.t:
            raise ValueError("pool time went backwards")
        self.cumulative += self.prob * (now - self.t)
        self.t = now
        if (y, n) == (self.y, self.n):
            return
        if y <= 0 or n <= 0:
            raise ValueError("a pool state needs reserves on both sides")
        self.window.observe(window_state(self.y, self.n), now)
        self.window.observe(window_state(y, n), now)
        self.y, self.n = y, n
        self.prob = n * PROBABILITY_SCALE // (y + n)
        if self.mark_times[-1] == now:
            self.marks[-1] = (self.cumulative, self.prob)
        else:
            self.mark_times.append(now)
            self.marks.append((self.cumulative, self.prob))

    def arbitrage(self, mark, now):
        """Arbitrage moves the pool to the measured mark along a fixed product."""
        self.update(*reserves_at(self.k, mark), now)

    def cumulative_at(self, t):
        i = bisect.bisect_right(self.mark_times, t) - 1
        if i < 0:
            raise ValueError("before the pool's first state")
        cumulative, prob = self.marks[i]
        return cumulative + prob * (t - self.mark_times[i])

    def twap(self, now, seconds):
        """The time-weighted YES probability over [now - seconds, now], clamped to [1, 9999]."""
        total = self.cumulative_at(now) - self.cumulative_at(now - seconds)
        return min(max(total * BPS // (seconds * PROBABILITY_SCALE), 1), BPS - 1)

    def buy(self, collateral, yes):
        """The AMM leg of a buy (pamm.BuyYes or BuyNo): split the collateral and
        swap the other side in. Returns the shares and the reserves after, or
        None when the router's quoteAmmBuy would not route there."""
        fee = default_fee(self.y, self.n)
        if yes:
            out = amount_out(collateral, self.n, self.y, fee)
            y, n = self.y - out, self.n + collateral
        else:
            out = amount_out(collateral, self.y, self.n, fee)
            y, n = self.y + collateral, self.n - out
        if out == 0 or abs(yes_bps(y, n) - yes_bps(self.y, self.n)) > MAX_PRICE_IMPACT_BPS:
            return None
        return collateral + out, y, n


class Series:
    """A minute VWAP is known at its end, never during the minute it measures."""

    def __init__(self, rows):
        self.t = [r[0] for r in rows]
        if any(b - a != 60 for a, b in zip(self.t, self.t[1:])):
            raise ValueError("trade marks must be one minute apart")
        self.prices = [r[1] for r in rows]
        self.cumulative = [0]
        for i in range(1, len(rows)):
            self.cumulative.append(self.cumulative[-1] + self.prices[i - 1] * (self.t[i] - self.t[i - 1]))

    def index(self, t):
        i = bisect.bisect_right(self.t, t) - 1
        if i < 0 or t > self.t[-1]:
            raise ValueError("outside the trade observations")
        return i

    def at(self, t):
        return self.prices[self.index(t)]

    def integral(self, t):
        i = self.index(t)
        return self.cumulative[i] + self.prices[i] * (t - self.t[i])

    def twap(self, t, seconds):
        return (self.integral(t) - self.integral(t - seconds)) // seconds


def uniform(seed, stream, i):
    """A uniform number in (0, 1) from SHA-256, the same on every platform."""
    h = hashlib.sha256(f"{seed}:{stream}:{i}".encode()).digest()
    return (int.from_bytes(h[:8], "big") + 0.5) / 2**64


def order_flow(seed, t0, t1, flow):
    """Poisson arrivals in [t0, t1), each a buy of one side with a log-uniform collateral size."""
    orders, t, i = [], t0, 0
    lo, hi = math.log(flow["size_min"]), math.log(flow["size_max"])
    while True:
        t += max(1, round(-math.log(uniform(seed, "gap", i)) * flow["mean_interarrival_s"]))
        if t >= t1:
            return orders
        yes = uniform(seed, "side", i) * BPS < flow["yes_share_bps"]
        size = round(math.exp(lo + uniform(seed, "size", i) * (hi - lo)))
        orders.append((t, yes, size))
        i += 1


class Side:
    """One vault side as the replay needs it: whole-share inventory, its sales and refills."""

    def __init__(self, inventory, t0):
        self.inventory = inventory
        self.initial = inventory
        self.sold = self.refilled = self.area = 0
        self.receipts = self.mark_value_bps = self.refill_cost_bps = 0
        self.sales = collections.deque()
        self.t = t0

    def advance(self, now):
        self.area += self.inventory * (now - self.t)
        self.t = now

    def for_sale(self):
        """All but one share (VAULT-SPEC 3.5 and D3)."""
        return self.inventory - 1 if self.inventory > 1 else 0

    def recent_sales(self, now):
        """Shares sold in (now - TURNOVER_WINDOW_S, now]."""
        while self.sales and self.sales[0][0] <= now - TURNOVER_WINDOW_S:
            self.sales.popleft()
        return sum(shares for _, shares in self.sales)


def vault_offer(design, pool, side, yes, now):
    """vaultOffer under a design: (price, shares, reason, depth). The D7 design
    is price "high" over 1,800 seconds with the whole-offer depth check at
    10,000 bps (1:1). A "partial" design offers at most the depth instead of
    nothing, and a "turnover_allowance" design also keeps the side's sales in
    the last TURNOVER_WINDOW_S seconds within the depth. reason is None for a
    full offer, "capped" for a smaller one, and the cause of a zero offer."""
    available = side.for_sale()
    if available == 0:
        return 0, 0, "empty", 0
    high, low, depth, ready = pool.window.read(window_state(pool.y, pool.n), now)
    if not ready:
        return 0, 0, "not_ready", 0
    if design["depth"] == "spot":
        depth = min(pool.y, pool.n)
    offer = available
    if design["depth"] != "none":
        cap = depth * BPS // design["depth_bps"]
        if cap < available and not design.get("partial"):
            return 0, 0, "depth", depth
        offer = min(offer, cap)
        if offer == 0:
            return 0, 0, "depth", depth
    if design.get("turnover_allowance"):
        offer = min(offer, max(depth - side.recent_sales(now), 0))
        if offer == 0:
            return 0, 0, "turnover", depth
    if design["price"] == "high":
        price = high if yes else BPS - low
    elif design["price"] == "twap":
        twap = pool.twap(now, design["window_s"])
        price = twap if yes else BPS - twap
    elif design["price"] == "spot":
        spot = yes_bps(pool.y, pool.n)
        price = spot if yes else BPS - spot
    else:
        raise ValueError(f"unknown price rule {design['price']}")
    return buy_price(price), offer, None if offer == available else "capped", depth


SIDE_METRICS = ("sold", "receipts", "refilled", "premium_at_sale_bps", "sale_to_end_bps", "refill_to_end_bps",
                "vs_hold_bps", "start_value_bps")
METRICS = (
    "orders", "collateral", "vault_collateral", "vault_shares", "vault_orders", "amm_collateral",
    "unrouted_collateral", "offered_orders", "capped_orders", "no_offer_empty", "no_offer_depth",
    "no_offer_turnover", "declined_orders", "below_mark_fills", "mark_value_bps", "twap_value_bps",
    "markout_value_bps", "touched_shares", "touched_amm_only_shares", "inventory_area", "sold", "deposited",
    "initial_inventory", "seconds",
) + tuple(f"{s}_{k}" for s in ("yes", "no") for k in SIDE_METRICS)


def replay(series, t0, t1, pool_cfg, design, behavior, refill_s, flow, seed, markout_s, lag_s=0, log=None):
    """One deterministic run. Returns the sums of METRICS, the lowest premium of
    a single fill over its mark, and the highest ratio of a side's sales in the
    last TURNOVER_WINDOW_S seconds to the depth at a fill. The pool applies each
    minute price with lag_s delay; the mark uses the latest completed minute.
    Each side is compared with holding its starting inventory to t1, with
    refills bought at the mark of their time. With a list as log, appends one
    record per order for the validation suite."""
    if behavior not in ("router", "compare"):
        raise ValueError(f"unknown buyer behavior {behavior}")
    if lag_s < 0 or markout_s < 0 or t1 <= t0:
        raise ValueError("invalid replay times")
    if t0 - series.t[0] < max(REFERENCE_TWAP_S, design["window_s"] + lag_s) or t1 + markout_s > series.t[-1]:
        raise ValueError("trade observations must cover the warm-up, pool lag and markout")
    pool = Pool(pool_cfg["liquidity"] ** 2, series.prices[0], series.t[0] + lag_s, design["window_s"])
    sides = {True: Side(pool_cfg["inventory"], t0), False: Side(pool_cfg["inventory"], t0)}
    m = dict.fromkeys(METRICS, 0)
    m["lowest_premium_bps"] = None
    m["peak_recent_sales_over_depth"] = 0
    m["initial_inventory"] = 2 * pool_cfg["inventory"]
    m["seconds"] = t1 - t0
    events = [(t + lag_s, 0, mark) for t, mark in zip(series.t[1:], series.prices[1:]) if t + lag_s < t1]
    if refill_s:
        events += [(t, 1, None) for t in range(t0 + refill_s, t1, refill_s)]
    events += [(t, 2, (yes, size)) for t, yes, size in order_flow(seed, t0, t1, flow)]
    events.sort(key=lambda e: (e[0], e[1]))
    for t, kind, payload in events:
        if t >= t0:
            for side in sides.values():
                side.advance(t)
        if kind == 0:
            pool.arbitrage(payload, t)
            continue
        yes_mark = series.at(t)
        if kind == 1:
            for yes, side in sides.items():
                top_up = max(side.initial - side.inventory, 0)
                side.inventory += top_up
                side.refilled += top_up
                side.refill_cost_bps += top_up * (yes_mark if yes else BPS - yes_mark)
            continue
        yes, collateral = payload
        side = sides[yes]
        mark = yes_mark if yes else BPS - yes_mark
        price, available, reason, depth = vault_offer(design, pool, side, yes, t)
        fill = min(shares_for(collateral, price), available) if available else 0
        cost = invoice_for(fill, price) if fill else 0
        rest = pool.buy(collateral - cost, yes) if collateral > cost else (0, pool.y, pool.n)
        only = pool.buy(collateral, yes)
        router_shares = fill + (rest[0] if rest else 0)
        only_shares = only[0] if only else 0
        use_vault = fill > 0 and (behavior == "router" or router_shares >= only_shares)
        m["orders"] += 1
        m["collateral"] += collateral
        m["offered_orders"] += available > 0
        m["capped_orders"] += reason == "capped"
        m["no_offer_empty"] += reason == "empty"
        m["no_offer_depth"] += reason == "depth"
        m["no_offer_turnover"] += reason == "turnover"
        if log is not None:
            log.append({"t": t, "yes": yes, "collateral": collateral, "price": price, "available": available,
                        "reason": reason, "fill": fill if use_vault else 0, "cost": cost if use_vault else 0,
                        "inventory_before": side.inventory, "recent_before": side.recent_sales(t),
                        "mark": mark, "window": pool.window.read(window_state(pool.y, pool.n), t),
                        "pool_bps": yes_bps(pool.y, pool.n)})
        if use_vault:
            side.inventory -= fill
            side.sold += fill
            side.receipts += cost
            side.mark_value_bps += fill * mark
            side.sales.append((t, fill))
            m["peak_recent_sales_over_depth"] = max(m["peak_recent_sales_over_depth"],
                                                    side.recent_sales(t) / depth if depth else 0)
            premium = (cost * BPS - fill * mark) / fill
            if m["lowest_premium_bps"] is None or premium < m["lowest_premium_bps"]:
                m["lowest_premium_bps"] = premium
            m["below_mark_fills"] += premium < 0
            later = series.at(t + markout_s)
            twap = series.twap(t, REFERENCE_TWAP_S)
            m["vault_collateral"] += cost
            m["vault_shares"] += fill
            m["vault_orders"] += 1
            m["mark_value_bps"] += fill * mark
            m["twap_value_bps"] += fill * (twap if yes else BPS - twap)
            m["markout_value_bps"] += fill * (later if yes else BPS - later)
            m["touched_shares"] += router_shares
            m["touched_amm_only_shares"] += only_shares
            leg, amm_in = rest, collateral - cost
        else:
            m["declined_orders"] += fill > 0
            leg, amm_in = only, collateral
        if amm_in:
            if leg:
                pool.update(leg[1], leg[2], t)
                m["amm_collateral"] += amm_in
            else:
                m["unrouted_collateral"] += amm_in
    start_mark, end_mark = series.at(t0), series.at(t1)
    for yes, side in sides.items():
        side.advance(t1)
        s = "yes" if yes else "no"
        start, end = (start_mark, end_mark) if yes else (BPS - start_mark, BPS - end_mark)
        m["inventory_area"] += side.area
        m["sold"] += side.sold
        m["deposited"] += side.refilled
        m[f"{s}_sold"] = side.sold
        m[f"{s}_receipts"] = side.receipts
        m[f"{s}_refilled"] = side.refilled
        m[f"{s}_premium_at_sale_bps"] = side.receipts * BPS - side.mark_value_bps
        m[f"{s}_sale_to_end_bps"] = side.mark_value_bps - side.sold * end
        m[f"{s}_refill_to_end_bps"] = side.refilled * end - side.refill_cost_bps
        m[f"{s}_vs_hold_bps"] = (side.receipts * BPS + side.inventory * end - side.refill_cost_bps
                                 - side.initial * end)
        m[f"{s}_start_value_bps"] = side.initial * start
    return m


def summarize(per_seed):
    """Pooled ratios over the seeds, with the range of the per-seed fill rate and
    premium. Premiums are gross receipts above the mark at sale, in bps per share
    sold; per-side values are collateral units per run."""
    s = {k: sum(p[k] for p in per_seed) for k in METRICS}
    runs = len(per_seed)

    def premium(collateral, shares, value):
        return round((collateral * BPS - value) / shares, 1) if shares else None

    def above(value):
        return round((s["vault_collateral"] * BPS / value - 1) * 100, 2) if value else None

    def pct(part, whole, digits=1):
        return round(part / whole * 100, digits) if whole else None

    def units(value_bps):
        return round(value_bps / BPS / UNIT / runs, 1)

    fill = [pct(p["vault_collateral"], p["collateral"]) for p in per_seed if p["collateral"]]
    prem = [premium(p["vault_collateral"], p["vault_shares"], p["mark_value_bps"])
            for p in per_seed if p["vault_shares"]]
    lowest = [p["lowest_premium_bps"] for p in per_seed if p["lowest_premium_bps"] is not None]
    result = {
        "orders": s["orders"],
        "vault_fill_pct": pct(s["vault_collateral"], s["collateral"]),
        "vault_fill_pct_range": [min(fill), max(fill)] if fill else None,
        "vault_orders_pct": pct(s["vault_orders"], s["orders"]),
        "amm_fallback_pct": pct(s["amm_collateral"], s["collateral"]),
        "unrouted_pct": pct(s["unrouted_collateral"], s["collateral"], 2),
        "offered_pct": pct(s["offered_orders"], s["orders"]),
        "capped_pct": pct(s["capped_orders"], s["orders"]),
        "no_offer_depth_pct": pct(s["no_offer_depth"], s["orders"]),
        "no_offer_turnover_pct": pct(s["no_offer_turnover"], s["orders"]),
        "no_offer_empty_pct": pct(s["no_offer_empty"], s["orders"]),
        "declined_pct": pct(s["declined_orders"], s["orders"]),
        "premium_vs_mark_bps": premium(s["vault_collateral"], s["vault_shares"], s["mark_value_bps"]),
        "premium_vs_mark_bps_range": [min(prem), max(prem)] if prem else None,
        "lowest_premium_bps": round(min(lowest), 1) if lowest else None,
        "fills_below_mark_pct": pct(s["below_mark_fills"], s["vault_orders"]),
        "premium_yes_bps": round(s["yes_premium_at_sale_bps"] / s["yes_sold"], 1) if s["yes_sold"] else None,
        "premium_no_bps": round(s["no_premium_at_sale_bps"] / s["no_sold"], 1) if s["no_sold"] else None,
        "receipts_vs_mark_pct": above(s["mark_value_bps"]),
        "receipts_vs_twap30_pct": above(s["twap_value_bps"]),
        "markout_bps": premium(s["vault_collateral"], s["vault_shares"], s["markout_value_bps"]),
        "buyer_shares_vs_amm_pct": round((s["touched_shares"] / s["touched_amm_only_shares"] - 1) * 100, 2)
        if s["touched_amm_only_shares"] else None,
        "sold_vs_initial": round(s["sold"] / s["initial_inventory"], 3),
        "refill_vs_initial": round(s["deposited"] / s["initial_inventory"], 3),
        "turnover": round(s["sold"] * (s["seconds"] / runs) / s["inventory_area"], 2) if s["inventory_area"] else None,
        "peak_30m_sales_over_depth": round(max(p["peak_recent_sales_over_depth"] for p in per_seed), 2),
    }
    for side in ("yes", "no"):
        initial = s["initial_inventory"] / 2
        result[side] = {
            "sold_vs_initial": round(s[f"{side}_sold"] / initial, 3),
            "refilled_vs_initial": round(s[f"{side}_refilled"] / initial, 3),
            "gross_receipts": round(s[f"{side}_receipts"] / UNIT / runs, 1),
            "premium_at_sale": units(s[f"{side}_premium_at_sale_bps"]),
            "sale_to_end": units(s[f"{side}_sale_to_end_bps"]),
            "refill_to_end": units(s[f"{side}_refill_to_end_bps"]),
            "vs_hold": units(s[f"{side}_vs_hold_bps"]),
            "vs_hold_pct": pct(s[f"{side}_vs_hold_bps"], s[f"{side}_start_value_bps"], 2),
        }
    return result


def select_windows(rows, rule):
    """Take a fixed window from the start of each of two continuous runs.

    The periods were sampled separately. Label the one with the smaller sum
    of squared minute price changes during replay "quiet" (earlier on a tie).
    The labels describe this pair only and do not influence any trade.
    """
    warmup, duration, markout = rule["warmup_s"], rule["duration_s"], rule["markout_s"]
    if duration <= 0 or min(warmup, markout) < 0 or any(s % 60 for s in (warmup, duration, markout)):
        raise ValueError("replay bounds must be whole minutes with positive duration")
    runs = []
    previous = None
    for row in rows:
        # Both amounts have six decimals. Round the aggregate price half up.
        if len(row) != 4 or not all(type(value) is int for value in row):
            raise ValueError("expected integer minute end, price, shares and collateral")
        t, price, shares, collateral = row
        if t % 60 or (previous is not None and t <= previous):
            raise ValueError("expected increasing UTC minute ends")
        if not 0 < collateral < shares or not 0 < price < BPS:
            raise ValueError("trade amounts and prices must be positive and below par")
        if price != (2 * BPS * collateral + shares) // (2 * shares):
            raise ValueError(f"incorrect VWAP at {t}")
        if previous is None or t - previous != 60:
            runs.append([])
        runs[-1].append(row)
        previous = t

    count = (warmup + duration + markout) // 60 + 1
    if len(runs) != 2 or any(len(run) < count for run in runs):
        raise ValueError(f"need two continuous runs of at least {count} minute observations each")
    windows = []
    for run in runs:
        start = run[0][0] + warmup
        prices = [r[1] for r in run[warmup // 60:(warmup + duration) // 60 + 1]]
        rv = math.sqrt(sum((b - a) ** 2 for a, b in zip(prices, prices[1:])))
        windows.append({"start": start, "end": start + duration, "realized_vol_bps": rv, "rows": run[:count]})
    quiet, volatile = sorted(windows, key=lambda w: w["realized_vol_bps"])
    return {"quiet": quiet, "volatile": volatile}


def load_windows(config):
    raw = (DATA / config["fixture"]).read_bytes()
    if hashlib.sha256(raw).hexdigest() != config["fixture_sha256"]:
        raise ValueError("trade observations do not match the configured SHA-256")
    fixture = json.loads(raw)
    if fixture["tokenId"] != config["yes_token_id"]:
        raise ValueError("expected the configured Polymarket YES token")
    return select_windows(fixture["rows"], config["replay"])


def run_key(window, pool, flow, behavior, refill_s, lag_s, design):
    return f"{window}/{pool}/{flow}/{behavior}/refill{refill_s}/lag{lag_s}/{design}"


GROUP_AXES = ("windows", "pools", "flows", "behaviors", "refill_s", "lag_s", "designs")


def run_config(config, windows):
    """Every run of the config, keyed by run_key. Each group replays the product
    of its axes, every case over the same seeds."""
    series = {name: Series(w["rows"]) for name, w in windows.items()}
    markout_s = config["replay"]["markout_s"]
    results = {}
    for group in config["groups"]:
        for case in itertools.product(*(group[axis] for axis in GROUP_AXES)):
            key = run_key(*case)
            if key in results:
                continue
            window, pool, flow, behavior, refill_s, lag_s, design = case
            w = windows[window]
            results[key] = summarize([
                replay(series[window], w["start"], w["end"], config["pools"][pool], config["designs"][design],
                       behavior, refill_s, config["flows"][flow], seed, markout_s, lag_s)
                for seed in range(config["seeds"])])
    return results


COLUMNS = {
    "fill": ("vault fill %", "vault_fill_pct"),
    "fill_range": ("fill % by seed", "vault_fill_pct_range"),
    "orders": ("orders filled %", "vault_orders_pct"),
    "amm": ("AMM %", "amm_fallback_pct"),
    "offered": ("offer %", "offered_pct"),
    "capped": ("offer capped %", "capped_pct"),
    "depth": ("no offer, depth %", "no_offer_depth_pct"),
    "turnover_refusal": ("no offer, allowance %", "no_offer_turnover_pct"),
    "empty": ("no offer, sold out %", "no_offer_empty_pct"),
    "declined": ("declined %", "declined_pct"),
    "premium": ("premium vs mark bps", "premium_vs_mark_bps"),
    "premium_range": ("premium bps by seed", "premium_vs_mark_bps_range"),
    "lowest": ("lowest single-fill premium bps", "lowest_premium_bps"),
    "below": ("fills below mark %", "fills_below_mark_pct"),
    "premium_yes": ("YES premium bps", "premium_yes_bps"),
    "premium_no": ("NO premium bps", "premium_no_bps"),
    "receipts_mark": ("gross receipts vs mark %", "receipts_vs_mark_pct"),
    "receipts_twap": ("gross receipts vs TWAP30 %", "receipts_vs_twap30_pct"),
    "markout": ("{markout_s} s markout bps", "markout_bps"),
    "buyer": ("buyer shares vs AMM %", "buyer_shares_vs_amm_pct"),
    "sold": ("sold / starting inventory", "sold_vs_initial"),
    "refill": ("refilled / starting inventory", "refill_vs_initial"),
    "turnover": ("sold / mean inventory", "turnover"),
    "peak": ("peak 30-min sales / depth", "peak_30m_sales_over_depth"),
}

# The tables of docs/VAULT-ECONOMICS.md. A row is a case of the view's designs,
# refills, lags and flows, and of its pools and buyer behaviors when it names
# them; the scenario names the window, pool, flow and buyers.
VIEWS = (
    {"title": "D7 rule of #14", "designs": ["d7"], "refills": [0], "lags": [0], "flows": ["baseline"],
     "columns": ["fill", "fill_range", "orders", "amm", "offered", "declined", "premium", "premium_range",
                 "lowest", "receipts_mark", "receipts_twap", "markout", "buyer", "sold"]},
    {"title": "Price rule", "designs": ["d7", "twap30", "spot"], "refills": [0], "lags": [0], "flows": ["baseline"],
     "pools": ["liquid", "thin"], "columns": ["fill", "amm", "declined", "premium", "premium_yes", "premium_no", "lowest", "below",
                 "receipts_mark", "receipts_twap", "markout", "buyer"]},
    {"title": "Window length of the recent high and the depth window",
     "designs": ["high5", "high15", "d7", "high60", "high120"], "refills": [0], "lags": [0], "flows": ["baseline"],
     "columns": ["fill", "amm", "declined", "premium", "premium_yes", "premium_no", "buyer"]},
    {"title": "Depth rule", "designs": ["depth_none", "depth_half", "d7", "depth_double", "depth_spot"],
     "refills": [0], "lags": [0], "flows": ["baseline"],
     "columns": ["fill", "amm", "offered", "depth", "empty", "declined", "premium", "sold"]},
    {"title": "Refills", "designs": ["d7", "twap30"], "refills": [0, 1800, 900], "lags": [0],
     "flows": ["baseline"],
     "columns": ["fill", "amm", "depth", "empty", "declined", "premium", "sold", "refill", "turnover", "peak"]},
    {"title": "Pool lag", "designs": ["d7", "twap30"], "refills": [0], "lags": [0, 60, 300], "flows": ["baseline"],
     "pools": ["liquid", "thin"], "columns": ["fill", "amm", "declined", "premium", "premium_yes", "premium_no", "below", "lowest",
                 "receipts_mark", "markout", "buyer"]},
    {"title": "Partial depth and the turnover allowance",
     "designs": ["d7", "d7_turnover", "d7_partial", "d7_partial_turnover"], "refills": [1800, 300], "lags": [0],
     "flows": ["baseline", "stress"], "pools": ["thin", "thin_large"], "behaviors": ["router"],
     "columns": ["fill", "amm", "offered", "capped", "depth", "turnover_refusal", "empty", "premium", "sold",
                 "peak"]},
)

# Per-side comparison with holding the starting inventory to the window end.
SIDE_VIEW = {"title": "Each side against holding to the window end", "designs": ["d7"], "refills": [0, 1800],
             "lags": [0, 300], "flows": ["baseline"], "behaviors": ["router"], "pools": ["liquid", "thin"]}
SIDE_COLUMNS = (("sold / starting inventory", "sold_vs_initial"), ("refilled / starting inventory", "refilled_vs_initial"),
                ("gross receipts", "gross_receipts"), ("premium at sale", "premium_at_sale"),
                ("sold shares, mark change to end", "sale_to_end"), ("refills, mark change to end", "refill_to_end"),
                ("vs holding", "vs_hold"), ("vs holding, % of starting value", "vs_hold_pct"))


def cell(value):
    if value is None:
        return "n/a"
    if isinstance(value, list):
        return f"{value[0]} to {value[1]}"
    return str(value)


def scenarios(config):
    """(window, pool, flow, behavior) in the order the groups first name them."""
    seen = []
    for group in config["groups"]:
        for scenario in itertools.product(group["windows"], group["pools"], group["flows"], group["behaviors"]):
            if scenario not in seen:
                seen.append(scenario)
    return seen


def rule_label(design, refill_s, lag_s):
    parts = [design]
    if refill_s:
        parts.append(f"refill {refill_s // 3600} h" if refill_s % 3600 == 0 else f"refill {refill_s // 60} min")
    if lag_s:
        parts.append(f"lag {lag_s} s")
    return ", ".join(parts)


def report(config, results):
    """Markdown tables of the results: one per view, rows by scenario, and the per-side table."""
    parts = []
    for view in VIEWS:
        cols = [COLUMNS[c] for c in view["columns"]]
        lines = ["| scenario | rule | " + " | ".join(c[0].format(**config["replay"]) for c in cols) + " |",
                 "| --- | --- | " + " | ".join("---:" for _ in cols) + " |"]
        for window, pool, flow, behavior in scenarios(config):
            if (flow not in view["flows"] or pool not in view.get("pools", [pool])
                    or behavior not in view.get("behaviors", [behavior])):
                continue
            for refill_s, lag_s, design in itertools.product(view["refills"], view["lags"], view["designs"]):
                key = run_key(window, pool, flow, behavior, refill_s, lag_s, design)
                if key in results:
                    lines.append(f"| {window} {pool} {flow} {behavior} | {rule_label(design, refill_s, lag_s)} | "
                                 + " | ".join(cell(results[key][c[1]]) for c in cols) + " |")
        parts.append(f"### {view['title']}\n\n" + "\n".join(lines) + "\n")
    view = SIDE_VIEW
    lines = ["| scenario | rule | side | " + " | ".join(c[0] for c in SIDE_COLUMNS) + " |",
             "| --- | --- | --- | " + " | ".join("---:" for _ in SIDE_COLUMNS) + " |"]
    for window, pool, flow, behavior in scenarios(config):
        if (flow not in view["flows"] or pool not in view.get("pools", [pool])
                or behavior not in view.get("behaviors", [behavior])):
            continue
        for refill_s, lag_s, design in itertools.product(view["refills"], view["lags"], view["designs"]):
            key = run_key(window, pool, flow, behavior, refill_s, lag_s, design)
            if key not in results:
                continue
            for side in ("yes", "no"):
                lines.append(f"| {window} {pool} {flow} {behavior} | {rule_label(design, refill_s, lag_s)} | "
                             f"{side.upper()} | " + " | ".join(cell(results[key][side][c[1]]) for c in SIDE_COLUMNS)
                             + " |")
    parts.append(f"### {view['title']}\n\n" + "\n".join(lines) + "\n")
    return "\n".join(parts)


def canonical(results):
    """The results as JSON with one case per line, keys sorted."""
    lines = [f"{json.dumps(key)}: {json.dumps(results[key], sort_keys=True, separators=(',', ':'))}"
             for key in sorted(results)]
    return "{\n" + ",\n".join(lines) + "\n}\n"


def cmd_run(args):
    config = json.loads(Path(args.config).read_text())
    results = run_config(config, load_windows(config))
    text = canonical(results)
    if args.check:
        if Path(args.results).read_text() != text:
            print(f"results differ from {args.results}", file=sys.stderr)
            return 1
        print(f"results match {args.results}")
    if args.write:
        Path(args.results).write_text(text)
        print(f"wrote {args.results}")
    if args.json:
        sys.stdout.write(text)
    else:
        print(report(config, results))
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run", help="replay the config and print the result tables")
    run.add_argument("--config", default=str(CONFIG))
    run.add_argument("--results", default=str(RESULTS))
    run.add_argument("--check", action="store_true", help="fail unless the results equal --results")
    run.add_argument("--write", action="store_true", help="write the results to --results")
    run.add_argument("--json", action="store_true", help="print the results as JSON instead of tables")
    return cmd_run(parser.parse_args(argv))


if __name__ == "__main__":
    sys.exit(main())
