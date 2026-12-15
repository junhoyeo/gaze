#!/usr/bin/env python3
"""Historical replay of the vault sale rule of docs/VAULT-SPEC.md D7.

The analysis and its results are in docs/VAULT-ECONOMICS.md. The replay
separates what was measured from what is modeled:

  measured  Kalshi quotes of the settled market PRES-2024-DJT: one-minute
            candles of the best YES bid and ask in two 12-hour windows and
            hourly candles for the window selection, captured from Kalshi's
            public market-data API by `fetch` into
            tools/vault_economics/kalshi_pres2024_djt.json. Kalshi's Developer
            Agreement does not allow sharing that file, so it is not committed.
  modeled   a Gaze pool that arbitrage moves to the measured mid-quote at
            every candle, at once or after a fixed lag, its depth, the vault
            inventory and refills, the arrival times, sides and sizes of buy
            orders, and how buyers choose between the router and the AMM.

Every price is compared with the measured mid only. Besides the D7 rule, the
replay runs TWAP and spot prices, other window lengths, other depth checks, a
partial offer, a rolling per-side turnover allowance and refills, and it
compares each vault side with holding its inventory to the end of the window.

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
    python3 tools/vault_economics.py fetch            # capture the fixture first (network)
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
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

DATA = Path(__file__).resolve().parent / "vault_economics"
FIXTURE = DATA / "kalshi_pres2024_djt.json"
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


# The measured reference that vault receipts are also compared with: the
# time-weighted mid-quote over the last 30 minutes.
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


def reserves_at(k, mid):
    """Reserves (y, n) whose YES probability is exactly mid and whose product is about k."""
    g = math.gcd(mid, BPS - mid)
    a, b = mid // g, (BPS - mid) // g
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

    def __init__(self, k, mid, now, window_seconds):
        self.k = k
        self.y, self.n = reserves_at(k, mid)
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

    def arbitrage(self, mid, now):
        """Arbitrage moves the pool to the measured mid along a fixed product."""
        self.update(*reserves_at(self.k, mid), now)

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
    """The measured mid-quote as a step function of time."""

    def __init__(self, rows):
        self.t = [r[0] for r in rows]
        self.mid = [(r[1] + r[2]) // 2 for r in rows]
        self.cumulative = [0]
        for i in range(1, len(rows)):
            self.cumulative.append(self.cumulative[-1] + self.mid[i - 1] * (self.t[i] - self.t[i - 1]))

    def index(self, t):
        i = bisect.bisect_right(self.t, t) - 1
        if i < 0:
            raise ValueError("before the first candle")
        return i

    def at(self, t):
        return self.mid[self.index(t)]

    def integral(self, t):
        i = self.index(t)
        return self.cumulative[i] + self.mid[i] * (t - self.t[i])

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
    "no_offer_turnover", "declined_orders", "below_mid_fills", "mark_value_bps", "twap_value_bps",
    "markout_value_bps", "touched_shares", "touched_amm_only_shares", "inventory_area", "sold", "deposited",
    "initial_inventory", "seconds",
) + tuple(f"{s}_{k}" for s in ("yes", "no") for k in SIDE_METRICS)


def replay(series, t0, t1, pool_cfg, design, behavior, refill_s, flow, seed, markout_s, lag_s=0, log=None):
    """One deterministic run. Returns the sums of METRICS, the lowest premium of
    a single fill over its mark, and the highest ratio of a side's sales in the
    last TURNOVER_WINDOW_S seconds to the depth at a fill. The pool applies each
    candle lag_s seconds after it; marks stay the measured mid at the fill time.
    Each side is compared with holding its starting inventory to t1, with
    refills bought at the mark of their time. With a list as log, appends one
    record per order for the validation suite."""
    if behavior not in ("router", "compare"):
        raise ValueError(f"unknown buyer behavior {behavior}")
    pool = Pool(pool_cfg["liquidity"] ** 2, series.mid[0], series.t[0], design["window_s"])
    sides = {True: Side(pool_cfg["inventory"], t0), False: Side(pool_cfg["inventory"], t0)}
    m = dict.fromkeys(METRICS, 0)
    m["lowest_premium_bps"] = None
    m["peak_recent_sales_over_depth"] = 0
    m["initial_inventory"] = 2 * pool_cfg["inventory"]
    m["seconds"] = t1 - t0
    events = [(t + lag_s, 0, mid) for t, mid in zip(series.t[1:], series.mid[1:]) if t + lag_s < t1]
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
        mid = series.at(t)
        if kind == 1:
            for yes, side in sides.items():
                top_up = max(side.initial - side.inventory, 0)
                side.inventory += top_up
                side.refilled += top_up
                side.refill_cost_bps += top_up * (mid if yes else BPS - mid)
            continue
        yes, collateral = payload
        side = sides[yes]
        mark = mid if yes else BPS - mid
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
            m["below_mid_fills"] += premium < 0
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
    start_mid, end_mid = series.at(t0), series.at(t1)
    for yes, side in sides.items():
        side.advance(t1)
        s = "yes" if yes else "no"
        start, end = (start_mid, end_mid) if yes else (BPS - start_mid, BPS - end_mid)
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

    fill = [pct(p["vault_collateral"], p["collateral"]) for p in per_seed]
    prem = [premium(p["vault_collateral"], p["vault_shares"], p["mark_value_bps"])
            for p in per_seed if p["vault_shares"]]
    lowest = [p["lowest_premium_bps"] for p in per_seed if p["lowest_premium_bps"] is not None]
    result = {
        "orders": s["orders"],
        "vault_fill_pct": pct(s["vault_collateral"], s["collateral"]),
        "vault_fill_pct_range": [min(fill), max(fill)],
        "vault_orders_pct": pct(s["vault_orders"], s["orders"]),
        "amm_fallback_pct": pct(s["amm_collateral"], s["collateral"]),
        "unrouted_pct": pct(s["unrouted_collateral"], s["collateral"], 2),
        "offered_pct": pct(s["offered_orders"], s["orders"]),
        "capped_pct": pct(s["capped_orders"], s["orders"]),
        "no_offer_depth_pct": pct(s["no_offer_depth"], s["orders"]),
        "no_offer_turnover_pct": pct(s["no_offer_turnover"], s["orders"]),
        "no_offer_empty_pct": pct(s["no_offer_empty"], s["orders"]),
        "declined_pct": pct(s["declined_orders"], s["orders"]),
        "premium_vs_mid_bps": premium(s["vault_collateral"], s["vault_shares"], s["mark_value_bps"]),
        "premium_vs_mid_bps_range": [min(prem), max(prem)] if prem else None,
        "lowest_premium_bps": round(min(lowest), 1) if lowest else None,
        "fills_below_mid_pct": pct(s["below_mid_fills"], s["vault_orders"]),
        "premium_yes_bps": round(s["yes_premium_at_sale_bps"] / s["yes_sold"], 1) if s["yes_sold"] else None,
        "premium_no_bps": round(s["no_premium_at_sale_bps"] / s["no_sold"], 1) if s["no_sold"] else None,
        "receipts_vs_mid_pct": above(s["mark_value_bps"]),
        "receipts_vs_twap30_pct": above(s["twap_value_bps"]),
        "markout_1h_bps": premium(s["vault_collateral"], s["vault_shares"], s["markout_value_bps"]),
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


def load_fixture(path=FIXTURE):
    if not Path(path).exists():
        sys.exit(f"{path} is missing. Capture it with: python3 tools/vault_economics.py fetch "
                 "(the Kalshi quotes are not committed; see docs/VAULT-ECONOMICS.md, section 2)")
    with open(path) as f:
        return json.load(f)


def run_key(window, pool, flow, behavior, refill_s, lag_s, design):
    return f"{window}/{pool}/{flow}/{behavior}/refill{refill_s}/lag{lag_s}/{design}"


GROUP_AXES = ("windows", "pools", "flows", "behaviors", "refill_s", "lag_s", "designs")


def run_config(config, fixture):
    """Every run of the config, keyed by run_key. Each group replays the product
    of its axes, every case over the same seeds."""
    series = {name: Series(w["rows"]) for name, w in fixture["windows"].items()}
    markout_s = config["replay"]["markout_s"]
    results = {}
    for group in config["groups"]:
        for case in itertools.product(*(group[axis] for axis in GROUP_AXES)):
            key = run_key(*case)
            if key in results:
                continue
            window, pool, flow, behavior, refill_s, lag_s, design = case
            w = fixture["windows"][window]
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
    "premium": ("premium vs mid bps", "premium_vs_mid_bps"),
    "premium_range": ("premium bps by seed", "premium_vs_mid_bps_range"),
    "lowest": ("lowest single-fill premium bps", "lowest_premium_bps"),
    "below": ("fills below mid %", "fills_below_mid_pct"),
    "premium_yes": ("YES premium bps", "premium_yes_bps"),
    "premium_no": ("NO premium bps", "premium_no_bps"),
    "receipts_mid": ("gross receipts vs mid %", "receipts_vs_mid_pct"),
    "receipts_twap": ("gross receipts vs TWAP30 %", "receipts_vs_twap30_pct"),
    "markout": ("1h markout bps", "markout_1h_bps"),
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
                 "lowest", "receipts_mid", "receipts_twap", "markout", "buyer", "sold"]},
    {"title": "Price rule", "designs": ["d7", "twap30", "spot"], "refills": [0], "lags": [0], "flows": ["baseline"],
     "pools": ["liquid", "thin"], "columns": ["fill", "amm", "declined", "premium", "premium_yes", "premium_no", "lowest", "below",
                 "receipts_mid", "receipts_twap", "markout", "buyer"]},
    {"title": "Window length of the recent high and the depth window",
     "designs": ["high5", "high15", "d7", "high60", "high120"], "refills": [0], "lags": [0], "flows": ["baseline"],
     "columns": ["fill", "amm", "declined", "premium", "premium_yes", "premium_no", "buyer"]},
    {"title": "Depth rule", "designs": ["depth_none", "depth_half", "d7", "depth_double", "depth_spot"],
     "refills": [0], "lags": [0], "flows": ["baseline"],
     "columns": ["fill", "amm", "offered", "depth", "empty", "declined", "premium", "sold"]},
    {"title": "Refills", "designs": ["d7", "twap30"], "refills": [0, 21600, 3600], "lags": [0],
     "flows": ["baseline"],
     "columns": ["fill", "amm", "depth", "empty", "declined", "premium", "sold", "refill", "turnover", "peak"]},
    {"title": "Pool lag", "designs": ["d7", "twap30"], "refills": [0], "lags": [0, 60, 300], "flows": ["baseline"],
     "pools": ["liquid", "thin"], "columns": ["fill", "amm", "declined", "premium", "premium_yes", "premium_no", "below", "lowest",
                 "receipts_mid", "markout", "buyer"]},
    {"title": "Partial depth and the turnover allowance",
     "designs": ["d7", "d7_turnover", "d7_partial", "d7_partial_turnover"], "refills": [3600, 300], "lags": [0],
     "flows": ["baseline", "stress"], "pools": ["thin", "thin_large"], "behaviors": ["router"],
     "columns": ["fill", "amm", "offered", "capped", "depth", "turnover_refusal", "empty", "premium", "sold",
                 "peak"]},
)

# Per-side comparison with holding the starting inventory to the window end.
SIDE_VIEW = {"title": "Each side against holding to the window end", "designs": ["d7"], "refills": [0, 3600],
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
        lines = ["| scenario | rule | " + " | ".join(c[0] for c in cols) + " |",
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
    fixture = load_fixture(DATA / config["fixture"])
    results = run_config(config, fixture)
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


# Capture from the Kalshi Trade API (public market-data endpoints, no authentication).
API = "https://api.elections.kalshi.com/trade-api/v2"
MARKET = "PRES-2024-DJT"
SELECTION = {
    "hourly_start": "2024-10-04T12:00:00Z",
    "hourly_end": "2024-11-07T00:00:00Z",
    "hours": 12,
    "mid_min_bps": 1000,
    "mid_max_bps": 9000,
    "warmup_s": 7200,
    "markout_s": 3600,
}
MARKET_FIELDS = ("ticker", "event_ticker", "title", "yes_sub_title", "rules_primary", "market_type",
                 "price_level_structure", "open_time", "close_time", "settlement_ts", "result",
                 "settlement_value_dollars", "volume_fp")


def utc(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def unix(text):
    return int(datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())


def price_bps(text):
    value = round(float(text) * BPS)
    if abs(float(text) * BPS - value) > 1e-6:
        raise ValueError(f"price {text} is not a whole basis point")
    return value


def candle_rows(candles):
    """[end_period_ts, yes_bid_bps, yes_ask_bps, volume] of every candle with both quotes."""
    rows = []
    for c in candles:
        bid, ask = c["yes_bid"]["close"], c["yes_ask"]["close"]
        if bid is None or ask is None:
            continue
        whole, _, cents = c["volume"].partition(".")
        if cents.strip("0"):
            raise ValueError(f"fractional volume {c['volume']}")
        rows.append([c["end_period_ts"], price_bps(bid), price_bps(ask), int(whole)])
    return rows


def select_windows(hourly, rule):
    """The quiet and the volatile window. Candidates are runs of `hours`
    consecutive hourly candles, each one hour after the previous (continuous
    trading), whose mid closes stay in [mid_min_bps, mid_max_bps]. Realized
    volatility is the root of the summed squared hourly changes of the mid,
    including the change into the first candle. The volatile window has the
    highest value; the quiet window the lowest among candidates whose volume
    is at least the median candidate volume. Ties go to the earlier window."""
    n = rule["hours"]
    cands = []
    for i in range(1, len(hourly) - n + 1):
        run = hourly[i - 1:i + n]
        if any(run[j][0] - run[j - 1][0] != 3600 for j in range(1, len(run))):
            continue
        mids = [(r[1] + r[2]) / 2 for r in run]
        if min(mids[1:]) < rule["mid_min_bps"] or max(mids[1:]) > rule["mid_max_bps"]:
            continue
        rv = math.sqrt(sum((mids[j] - mids[j - 1]) ** 2 for j in range(1, len(mids))))
        cands.append({"start": run[0][0], "end": run[-1][0], "realized_vol_bps": round(rv, 1),
                      "volume": sum(r[3] for r in run[1:])})
    volumes = sorted(c["volume"] for c in cands)
    median = volumes[len(volumes) // 2]
    volatile = max(cands, key=lambda c: (c["realized_vol_bps"], -c["start"]))
    quiet = min((c for c in cands if c["volume"] >= median), key=lambda c: (c["realized_vol_bps"], c["start"]))
    vols = sorted(c["realized_vol_bps"] for c in cands)
    stats = {"candidates": len(cands), "median_volume": median,
             "realized_vol_bps_quantiles": [vols[int(q * (len(vols) - 1))] for q in (0, 0.25, 0.5, 0.75, 1)]}
    return quiet, volatile, stats


def fetch_json(path, params, requests):
    url = f"{API}{path}" + (f"?{urllib.parse.urlencode(params)}" if params else "")
    req = urllib.request.Request(url, headers={"Accept": "application/json",
                                               "User-Agent": "gaze-vault-economics"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        body = resp.read()
        requests.append({"url": url, "params": params, "status": resp.status,
                         "retrieved_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                         "sha256": hashlib.sha256(body).hexdigest()})
    return json.loads(body)


def dump_fixture(obj):
    """JSON with one candle row per line."""
    rows = {}

    def strip(o):
        if isinstance(o, dict):
            return {k: strip(v) for k, v in o.items()}
        if isinstance(o, list) and o and all(isinstance(r, list) for r in o):
            key = f"@rows{len(rows)}@"
            rows[key] = o
            return key
        return o

    text = json.dumps(strip(obj), indent=1)
    for key, rs in rows.items():
        body = ",\n".join("  " + json.dumps(r, separators=(",", ":")) for r in rs)
        text = text.replace(json.dumps(key), "[\n" + body + "\n ]")
    return text + "\n"


def cmd_fetch(args):
    requests = []
    market = fetch_json(f"/historical/markets/{MARKET}", None, requests)["market"]
    rule = SELECTION
    hourly = candle_rows(fetch_json(f"/historical/markets/{MARKET}/candlesticks",
                                    {"start_ts": unix(rule["hourly_start"]), "end_ts": unix(rule["hourly_end"]),
                                     "period_interval": 60}, requests)["candlesticks"])
    requests[-1]["rows"] = len(hourly)
    quiet, volatile, stats = select_windows(hourly, rule)
    windows = {}
    for name, w in (("quiet", quiet), ("volatile", volatile)):
        params = {"start_ts": w["start"] - rule["warmup_s"], "end_ts": w["end"] + rule["markout_s"],
                  "period_interval": 1}
        rows = candle_rows(fetch_json(f"/historical/markets/{MARKET}/candlesticks", params,
                                      requests)["candlesticks"])
        requests[-1]["rows"] = len(rows)
        windows[name] = dict(w, start_utc=utc(w["start"]), end_utc=utc(w["end"]),
                             columns=["end_period_ts", "yes_bid_bps", "yes_ask_bps", "volume"], rows=rows)
    fixture = {
        "description": "Measured Kalshi quotes of PRES-2024-DJT for the vault replay of docs/VAULT-ECONOMICS.md. "
                       "Rows are candles: the end of the period (Unix seconds, UTC), the best YES bid and ask "
                       "at that time in basis points of one dollar, and contracts traded in the period. Some "
                       "periods have no candle; the replay holds the previous quote through them.",
        "source": {
            "provider": "Kalshi, public market-data endpoints of the Trade API v2, no authentication",
            "api": API,
            "documentation": [
                "https://docs.kalshi.com/getting_started/quick_start_market_data",
                "https://docs.kalshi.com/getting_started/historical_data",
                "https://docs.kalshi.com/api-reference/historical/get-historical-market-candlesticks",
            ],
            "terms": "docs.kalshi.com states that API use is governed by the Kalshi Developer Agreement "
                     "(https://kalshi.com/developer-agreement). The documentation states no data license.",
            "captured_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "tool": "python3 tools/vault_economics.py fetch",
        },
        "market": {k: market.get(k) for k in MARKET_FIELDS},
        "requests": requests,
        "selection": dict(rule, **stats),
        "hourly": {"columns": ["end_period_ts", "yes_bid_bps", "yes_ask_bps", "volume"], "rows": hourly},
        "windows": windows,
    }
    Path(args.out).write_text(dump_fixture(fixture))
    print(f"wrote {args.out}: {len(hourly)} hourly rows, "
          + ", ".join(f"{k} {utc(v['start'])} to {utc(v['end'])} ({len(v['rows'])} rows)" for k, v in windows.items()))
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
    run.set_defaults(func=cmd_run)
    fetch = sub.add_parser("fetch", help="recapture the fixture from the Kalshi API")
    fetch.add_argument("--out", default=str(FIXTURE))
    fetch.set_defaults(func=cmd_fetch)
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
