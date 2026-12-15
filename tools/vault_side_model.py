#!/usr/bin/env python3
"""Independent model of one vault side (docs/VAULT-SPEC.md sections 2 to 4 and
D6) and the generator of r/gaze/router/vaultside_model_test.gno.

The clean-room reviewers wrote this model from the specification text only. It
has two forms:
  IntSide   - the integer rules of section 3 and D6, with every floor as
              written. A stake accrues share-time through the per-scale time
              index T and its own snapshot, without visiting other stakes.
  ExactSide - the ideal values with fractions.Fraction (section 2), on the real
              integer D (unowned dust shrinks like a stake that nobody holds).
              It integrates the exact inventory of every owner over time, one
              owner at a time, so it is slow and shares no state with IntSide.
run() replays a tape on both and checks after every operation: integer
deposits never exceed their exact values, U is a lower bound on the exact
ownerless inventory, gains fit in the collateral held, P stays in
[10^27, 10^36], the gain cap never binds, each owner's score is at most its
exact share-time with the shortfall inside the bounds derived in the comments,
the scores sum to at most L, L is at least the exact owned share-time, no
reward exceeds the owner's exact proportional part of the pot, scores and L
stay fixed after the award, and sale collateral and incentives reconcile
separately.

Regenerate the repository test from the repository root:
    python3 tools/vault_side_model.py
This writes r/gaze/router/vaultside_model_test.gno (the small scenario set).
For the full scenario set, the long random histories and the error statistics,
write elsewhere:
    python3 tools/vault_side_model.py --full /path/to/vaultside_full_test.gno
Copy the full output in place of the small test in a detached checkout to replay it.
Run the independent claim-timing property with --timing: two sides share one
clock and one budget split by D6.4, and every prefix of every tape must give
each owner and the treasury the same lifetime value with and without extra
claims. Any bound violation or difference fails the run.
"""
from fractions import Fraction as F
import random, sys

P0, PMIN, SF = 10**36, 10**27, 10**9
FINE = 10**36
MIN_AVG = 10**18       # D6.4: a side qualifies when floor(L / H) reaches 10^18 fine units
U256 = 2**256
TIME_CAP = 2**63       # section 4: the seconds of a market sum to less than 2^63

class Abort(Exception): pass

def chk(x):
    if not (0 <= x < U256): raise Abort("overflow")
    return x

class Stake:
    def __init__(s):
        s.d = 0; s.Pt = P0; s.St = 0; s.kt = 0; s.pending = 0; s.claimed = 0
        s.Tt = 0; s.saved = 0; s.rewarded = False; s.rpaid = 0

class IntSide:
    def __init__(v):
        v.D = 0; v.U = 0; v.P = P0; v.k = 0; v.S = {0: 0}; v.coll = 0; v.n = 0; v.cap_bound = False
        v.T = {0: 0}; v.L = 0; v.pot = None; v.held = 0
    def s(v, k): return v.S.get(k, 0)
    def t(v, k): return v.T.get(k, 0)
    def for_sale(v): return v.D - 1 if (v.n > 0 and v.D > 0) else 0
    def owned(v): return v.D * FINE - v.U
    def sale(v, Q, E):
        if v.pot is not None: raise Abort("sale after the award")
        if not (0 < Q <= v.for_sale()): raise Abort("bad Q")
        v.S[v.k] = chk(v.s(v.k) + v.P * E // v.D)
        v.coll = chk(v.coll + E)
        v.U = v.U * (v.D - Q) // v.D
        num = chk(v.P * (v.D - Q))
        while num // v.D < PMIN:
            num = chk(num * SF); v.k += 1; v.S.setdefault(v.k, 0); v.T.setdefault(v.k, 0)
        v.P = num // v.D
        if v.P == 0: raise Abort("P zero")
        v.D -= Q
    def advance(v, dt):
        # D6.1: pre-change inventory and product over dt seconds. L survives resets.
        if dt < 0 or dt and v.pot is not None: raise Abort("bad advance")
        v.L = chk(v.L + v.owned() * dt)
        v.T[v.k] = chk(v.t(v.k) + v.P * dt)
    def compounded(v, st): return v.fine(st) // FINE
    def fine(v, st):
        if st.d == 0: return 0
        k = v.k - st.kt
        if k > 8: return 0
        return (st.d * v.P // st.Pt) // 10**(9 * k)
    def gain_uncapped(v, st):
        if st.d == 0: return 0
        G = (v.s(st.kt) - st.St) + sum(v.s(st.kt + j) // 10**(9 * j) for j in range(1, 9))  # 3.4 as amended
        return chk(st.d * G // (st.Pt * FINE) - st.claimed)
    def gain(v, st):
        g = v.gain_uncapped(st)
        if g > v.coll: v.cap_bound = True
        return min(g, v.coll)
    def score(v, st):
        # D6.2: T normalized exactly as G in 3.4.
        if st.d == 0: return st.saved
        GT = (v.t(st.kt) - st.Tt) + sum(v.t(st.kt + j) // 10**(9 * j) for j in range(1, 9))
        assert st.d * GT < 2**366   # section 4: a score numerator needs up to 366 bits
        return chk(st.saved + st.d * GT // st.Pt)
    def award(v, amount):
        # Settlement freezes every side: one that does not qualify gets a zero pot, even without L.
        if v.pot is not None or amount and v.L == 0: raise Abort("bad award")
        v.pot = amount; v.held = amount
    def reward(v, st):
        if v.pot is None or st.rewarded or v.L == 0: return 0
        assert v.pot * v.score(st) < 2**309   # section 4: a reward numerator needs up to 309 bits
        return v.pot * v.score(st) // v.L
    def realize(v, st):
        if v.pot is None or st.rewarded: return
        r = v.reward(st); st.pending += r; st.rpaid = r; v.held -= r; st.rewarded = True
    def claim(v, st):
        g = v.gain(st); st.claimed += g; v.coll -= g; st.pending += g
        v.realize(st)
        payout = st.pending; st.pending = 0
        return payout
    def settle(v, st):
        g = v.gain(st); st.pending += g; v.coll -= g
        sc = v.score(st); v.realize(st); st.saved = sc
        st.claimed = 0; st.d = v.fine(st); st.Pt = v.P; st.St = v.s(v.k); st.kt = v.k; st.Tt = v.t(v.k)
    def finish(v, st, was):
        act = st.d != 0
        if act and not was: v.n += 1
        if was and not act:
            v.n -= 1
            if v.n == 0: v.U = v.D * FINE; v.P = P0; v.k = 0; v.S = {0: 0}; v.T = {0: 0}
    def deposit(v, st, a):
        if v.pot is not None: raise Abort("deposit after the award")
        was = st.d != 0; v.settle(st); st.d += a * FINE; v.D = chk(v.D + a); v.finish(st, was)
    def withdraw(v, st, a):
        was = st.d != 0; v.settle(st); whole = st.d // FINE; out = min(a, whole); st.d -= out * FINE; v.D -= out
        if out == whole: v.U += st.d; st.d = 0
        v.finish(st, was); return out

class ExactSide:
    """Direct proportional allocation; no product, scale, sum, time index or
    snapshot. x and U are measured in fine units, tau in fine-unit-seconds. A
    full exit releases the entire exact residual, including any discrepancy
    between the integer and exact stakes. Both ledgers use the same actual
    whole-share cash flows and removals.
    """
    def __init__(e, n):
        e.x = [F(0)] * n; e.y = [F(0)] * n; e.paid = [F(0)] * n; e.U = F(0); e.tau = [F(0)] * n
    def sale(e, D, Q, E):
        f = F(D - Q, D); e.U *= f
        for i, x in enumerate(e.x):
            e.y[i] += x * E / (D * FINE)
            e.x[i] *= f
    def advance(e, dt):
        for i, x in enumerate(e.x): e.tau[i] += x * dt
    def claim(e, i):
        # Exact accrued collateral needs no product snapshot or rebase.
        e.paid[i] += e.y[i]; e.y[i] = F(0)
    def remove(e, i):
        e.U += e.x[i]; e.x[i] = F(0)

def upd(stats, k, x, fn=max):
    stats[k] = fn(stats.get(k, x), x)

def measure(stats, label, value, bound):
    assert 0 <= value < bound or value == bound == 0, (label, value, bound)
    if label+'_max' not in stats or value > stats[label+'_max']:
        stats[label+'_max'] = value
        stats[label+'_bound_at_max'] = bound
    if bound: upd(stats, label+'_max_fraction_of_bound', F(value, bound))

def count(stats, k, n=1):
    stats[k] = stats.get(k, 0) + n

def value(v, s):
    """The exact value of an integer stake in fine units, before the floors of 3.4."""
    return F(s.d * v.P, s.Pt * SF**(v.k - s.kt))

def run(ops, nst, stats, emit):
    v = IntSide(); ex = ExactSide(nst); st = [Stake() for _ in range(nst)]
    received = 0; paid = [0] * nst; moved = [0] * nst; lines = []
    events = sales = lifetime_sales = d_max = H = 0
    # Per-owner score bounds. An integer score is the floor of the integer stake value
    # integrated over time: rate[i] is that integral with no floor. Each saved
    # snapshot floors once and drops below one unit of T in each of up to eight
    # later scales (8 * d / P_t), plus less than 0.12 from scales more than eight
    # later, so rate - score < 2 + 8 * d / P_t per snapshot. The integer value of a
    # stake is below its exact value by less than one fine unit per settle and
    # 10^-27 of the stake per sale since the stake entered (3.8), so its time
    # integral bounds the exact share-time minus rate.
    rate = [F(0)] * nst; floors = [F(0)] * nst; vgap = [F(0)] * nst
    since = [[0, 0, F(0)] for _ in range(nst)]   # settles, sales, largest exact stake
    ogap = F(0)                                  # owned-time bound from 3.8
    frozen = None; last = (0, [0] * nst)
    for op in ops:
        was_active = v.n > 0; kind = op[0]; out = 0
        if kind in ('dep', 'wd'):
            i = op[1]; s = st[i]
            if s.d:
                floors[i] += 2 + 8 * F(s.d, s.Pt); since[i][0] += 1
            moved[i] += v.gain(s)
        if kind == 'adv':
            dt = op[1]; owned = v.owned()
            old = sum(1 for s in st if s.d and v.k - s.kt > 8)
            gap_limit = events + old + F(sales * d_max * FINE, PMIN)
            mass = sum(value(v, s) for s in st if s.d and v.k - s.kt <= 8)
            measure(stats, 'gap', owned - mass, gap_limit)
            ogap += gap_limit * dt
            for i, s in enumerate(st):
                if not s.d: continue
                val = value(v, s); limit = since[i][0] + since[i][1] * since[i][2] / PMIN
                measure(stats, 'value_gap', ex.x[i] - val, limit)
                rate[i] += val * dt; vgap[i] += limit * dt
            v.advance(dt); ex.advance(dt); H += dt
            assert H < TIME_CAP
        elif kind == 'dep':
            i, a = op[1], op[2]; v.deposit(st[i], a); ex.x[i] += a * FINE
        elif kind == 'wd':
            i, a = op[1], op[2]; out = v.withdraw(st[i], a); ex.x[i] -= out * FINE
            if not st[i].d: ex.remove(i); since[i] = [0, 0, F(0)]
        elif kind == 'claim':
            i = op[1]; moved[i] += v.gain(st[i]); out = v.claim(st[i]); paid[i] += out; ex.claim(i)
        elif kind == 'sale':
            assert 0 < op[2] <= op[1]   # whole-share invoices at most par
            Dold = v.D; v.sale(op[1], op[2]); ex.sale(Dold, op[1], op[2]); received += op[2]
            assert PMIN <= v.P <= P0, v.P
            for i, s in enumerate(st):
                if s.d: since[i][1] += 1
        elif kind == 'award':
            assert op[1] == 0 or qualifies(v, H), 'a pot for a side that does not qualify'
            v.award(op[1]); count(stats, 'awards' if op[1] else 'zero_awards')
            frozen = (v.L, [v.score(s) for s in st], [v.reward(s) for s in st])
            if op[1]:
                count(stats, 'awards_one_share', int(v.D == 1)); count(stats, 'awards_subshare', int(0 < v.owned() < FINE))
                count(stats, 'awards_after_reset', int(v.n == 0))
        else:
            raise ValueError(op)
        for i in range(nst):
            since[i][2] = max(since[i][2], ex.x[i])
        sales += int(kind == 'sale'); lifetime_sales += int(kind == 'sale')
        events += int(kind in ('sale', 'dep', 'wd'))
        if was_active and not v.n: events = sales = 0; count(stats, 'resets')
        d_max = v.D if was_active and not v.n else max(d_max, v.D)
        # Only a sale can change earnings since a snapshot. Include every later
        # scale, even those omitted by the eight-scale read.
        if kind == 'sale':
            for stake in st:
                if not stake.d: continue
                exact_sum = v.s(stake.kt) - stake.St + sum(
                    F(x, SF**(k-stake.kt)) for k, x in v.S.items() if k > stake.kt and x)
                exact_gain = F(stake.d, stake.Pt * FINE) * exact_sum
                read_sum = v.s(stake.kt) - stake.St + sum(
                    v.s(stake.kt + j) // SF**j for j in range(1, 9))
                read_gain = F(stake.d * read_sum, stake.Pt * FINE)
                payable = v.gain_uncapped(stake) + stake.claimed
                measure(stats, 'later_scales', exact_gain - read_gain, F(1, 10**7))
                measure(stats, 'whole_floor', read_gain - payable, 1)
                measure(stats, 'snapshot', exact_gain - payable, 1 + F(1, 10**7))
        # Section 4 bounds: S grows by at most P per sale, T by P per second.
        assert max(v.S.values()) <= lifetime_sales * P0 and max(v.T.values()) <= H * P0 and v.L < 2**246
        # Sale collateral and incentives reconcile separately (D6.5).
        pot = v.pot or 0
        assert received + pot == v.coll + v.held + sum(s.pending for s in st) + sum(paid), op
        assert pot == v.held + sum(s.rpaid for s in st)
        assert received == v.coll + sum(moved), op
        comp = [v.compounded(s) for s in st]; gn = [v.gain_uncapped(s) for s in st]
        assert sum(comp) <= v.D, (op, comp, v.D)
        assert sum(gn) <= v.coll, (op, gn, v.coll)   # sum gains + pending <= collateral received - paid
        assert not v.cap_bound
        true_owned = sum(ex.x)
        assert true_owned + ex.U == v.D * FINE
        assert 0 <= v.U <= ex.U and true_owned <= v.owned()
        for i, s in enumerate(st):
            assert 0 <= v.fine(s) <= ex.x[i]
            if emit:
                cs = ex.x[i] / FINE - comp[i]; cc = ex.paid[i] + ex.y[i] - (moved[i] + gn[i])
                upd(stats, 'cum_sh_max', cs); upd(stats, 'cum_coll_max', cc); upd(stats, 'cum_coll_min', cc, min)
        # D6.2 and D6.5 per owner: score <= rate <= exact share-time, the scores sum
        # to at most L, L covers the exact owned share-time, and no reward exceeds
        # the owner's exact proportional part of the pot. Only time moves a score or
        # L: settling saves the same score, and claims and sales leave both alone.
        scores = [v.score(s) for s in st]
        if kind != 'adv':
            assert (v.L, scores) == last, 'score or L moved without time'
        else:
            exact_time = sum(ex.tau)
            assert sum(scores) <= v.L and exact_time <= v.L
            measure(stats, 'owned_time_gap', v.L - exact_time, ogap)
            for i, s in enumerate(st):
                assert scores[i] <= rate[i] <= ex.tau[i], (op, i)
                measure(stats, 'score_floor', rate[i] - scores[i], floors[i] + (2 + 8 * F(s.d, s.Pt) if s.d else 0))
                measure(stats, 'score_value_gap', ex.tau[i] - rate[i], vgap[i])
        last = (v.L, scores)
        if frozen:
            # Each stake's part is fixed at the award, realized or not, and counted once.
            rew = [s.rpaid if s.rewarded else v.reward(s) for s in st]
            assert frozen == (v.L, scores, rew), 'score, L or a reward moved after the award'
        if kind == 'award' and v.pot:
            exact_time = sum(ex.tau)
            assert sum(rew) <= v.pot
            for i in range(nst):
                ideal = v.pot * ex.tau[i] / exact_time
                assert rew[i] <= ideal
                upd(stats, 'reward_ideal_shortfall_max', ideal - rew[i])
            measure(stats, 'reward_remainder', v.pot - sum(rew), nst + F(v.pot * (v.L - sum(scores)), v.L))
            if v.pot: upd(stats, 'reward_remainder_max_fraction', F(v.pot - sum(rew), v.pot))
            count(stats, 'exited_owner_rewards', sum(1 for i, s in enumerate(st) if not s.d and rew[i]))
        upd(stats, 'max_scale', v.k); count(stats, 'ops')
        upd(stats, 'max_S_bits', max(x.bit_length() for x in v.S.values()))
        upd(stats, 'max_T_bits', max(x.bit_length() for x in v.T.values()))
        upd(stats, 'max_L_bits', v.L.bit_length())
        upd(stats, 'min_P', v.P, min)
        if emit:
            a1 = op[1] if len(op) > 1 else 0
            a2 = op[2] if len(op) > 2 else 0
            e = [v.D, v.P, v.k, v.s(v.k), v.coll, out, v.n, v.U, v.for_sale(), v.L,
                 v.held - sum(v.reward(s) for s in st)]
            for i, s in enumerate(st):
                e += [v.fine(s), v.gain(s), s.pending + v.reward(s), s.claimed, scores[i]]
            lines.append(' '.join(str(x) for x in [kind, a1, a2] + e))
    return lines

def apply(v, st, op):
    k = op[0]
    if k == 'dep': v.deposit(st[op[1]], op[2])
    elif k == 'wd': return v.withdraw(st[op[1]], op[2])
    elif k == 'claim': return v.claim(st[op[1]])
    elif k == 'sale': v.sale(op[1], op[2])
    elif k == 'adv': v.advance(op[1])
    elif k == 'award': v.award(op[1])
    else: raise ValueError(op)
    return 0

def qualifies(v, H):
    return H > 0 and v.L // H >= MIN_AVG

def side_op(r, v, st, closed, big, with_claims, H):
    """One valid operation on a side, or None. After the close a side only has
    withdrawals and claims: trading, deposits and time stop at the close."""
    c = r.randrange(12); i = r.randrange(len(st))
    kind = ('wd' if c < 7 else 'claim') if closed else (
        ['adv', 'adv', 'dep', 'dep', 'dep', 'wd', 'wd', 'sale', 'sale', 'sale', 'claim', 'claim'][c])
    if kind == 'adv':
        dt = r.choice([0, 1, r.randrange(1, 3600), r.randrange(1, 10**6), r.randrange(1, 2**40)])
        return ('adv', dt) if H + dt < TIME_CAP else None
    if kind == 'dep':
        a = r.choice([1, r.randrange(1, 1000), r.randrange(1, 10**12), r.randrange(1, 2**62 if big else 10**15)])
        return ('dep', i, a) if v.D + a < 2**63 else None
    if kind == 'wd':
        if not st[i].d: return None
        cp = v.compounded(st[i]); return ('wd', i, r.choice([max(cp, 1), max(cp // 2, 1), cp + 7, 1]))
    if kind == 'sale':
        fs = v.for_sale()
        if fs == 0: return None
        q = max(1, min(fs, r.choice([fs, fs, 1, r.randrange(1, fs + 1), fs - fs // 1000])))
        return ('sale', q, r.choice([1, q, r.randrange(1, q + 1)]))
    if not with_claims or not (st[i].pending or v.gain(st[i]) or v.reward(st[i])): return None
    return ('claim', i)

def budget(r):
    return r.choice([1, r.randrange(1, 10**12), r.randrange(1, 2**63)])

def skewed_seq(seed, n):
    """A floor-share side with a small continuing stake among ownerless dust.
    Cycle an independent third depositor through trades and time before one
    close, award the side and let every owner exit and claim.
    """
    r = random.Random(seed); major = r.randrange(10**9, 10**11)
    ops = [('adv', 5), ('dep', 0, 1), ('dep', 1, major), ('adv', 60), ('sale', major, major//2), ('wd', 1, 1)]
    while len(ops) + 5 < n:
        refill = r.randrange(5_000, 20_000)
        ops += [('adv', r.randrange(1, 600)), ('dep', 2, refill), ('sale', 1, 1), ('adv', r.randrange(0, 60)),
                ('wd', 2, refill)]
    return ops + [('award', r.randrange(10**15, 2**62)), ('wd', 0, 1), ('claim', 0), ('claim', 1), ('claim', 2)]

def rnd_seq(seed, n, nst, big=False, with_claims=True):
    """At most n operations: a draw without a valid operation is skipped, and after
    the close the tape ends once no stake has shares to withdraw or anything to claim.
    The side is awarded once after the close, with a zero pot unless it qualifies."""
    if seed % 50 == 0 and n >= 1500:
        return skewed_seq(seed, n)
    r = random.Random(seed); v = IntSide(); st = [Stake() for _ in range(nst)]; ops = []; H = 0
    close_at = r.randrange(n // 2, n) if n > 1 else 0
    award_at = r.randrange(close_at, n) if n > 1 else 0
    idle = 0
    while len(ops) < n and idle < 1000:
        if v.pot is None and len(ops) >= close_at and (len(ops) >= award_at or idle > 100):
            op = ('award', budget(r) if qualifies(v, H) else 0)
        else:
            op = side_op(r, v, st, len(ops) >= close_at, big, with_claims, H)
        if op is None:
            idle += 1; continue
        idle = 0; apply(v, st, op); ops.append(op); H += op[1] if op[0] == 'adv' else 0
    return ops

def build(prefix, nst, body):
    v = IntSide(); st = [Stake() for _ in range(nst)]; ops = []
    def do(o):
        apply(v, st, o); ops.append(o)
    for o in prefix: do(o)
    body(v, do)
    return ops

def scenarios(small=False):
    nr = 24 if small else 400
    S = {'random_a': (rnd_seq(1, nr, 4), 4), 'random_big': (rnd_seq(4, nr, 4, big=True), 4)}
    D = 2**62 - 12345
    # Near 2^62 inventory and 2^62 seconds: L near 2^243 and pot * score near 2^305.
    S['large'] = ([('adv', 7), ('dep', 0, D - 3), ('dep', 1, 3), ('adv', 2**61), ('sale', D - 1, D - 1),
                   ('adv', 2**61 - 99), ('wd', 1, 10), ('wd', 0, 2**62), ('claim', 0), ('dep', 2, 2**62 - 1),
                   ('adv', 12345), ('sale', 2**62 - 1, 5), ('award', 2**63 - 1), ('claim', 0), ('claim', 1),
                   ('wd', 2, 2**62), ('claim', 2)], 3)
    def dust(v, do):
        for rd in range(4 if small else 34):
            do(('adv', 1 + 37 * rd))
            do(('sale', v.for_sale(), min(v.for_sale(), 1_000_003 + rd))); do(('dep', rd % 3, 1_000_000))
            if rd % (15 if small else 5) == 4: do(('claim', (rd + 1) % 3))
        do(('adv', 600)); do(('award', 10**12 + 39))
        for i in range(3): do(('wd', i, 2**62)); do(('claim', i))
    S['dust_refill'] = (build([('dep', 0, 1_000_000), ('dep', 1, 1_000_000)], 3, dust), 3)
    def turn(v, do):
        for rd in range(3 if small else 40):
            do(('adv', 3600 + rd)); h = v.D // 2; do(('sale', h, h//2 + rd)); do(('dep', rd % 2, h))
            assert v.for_sale() == v.D - 1
        # One provider exits after the close and before the award.
        for o in [('adv', 1), ('wd', 0, 2**62), ('award', 999_999_999_999), ('claim', 0), ('wd', 1, 2**62),
                  ('claim', 1)]: do(o)
    S['turnover'] = (build([('dep', 0, 10**12), ('dep', 1, 777)], 2, turn), 2)
    def scales(v, do):
        rd = 0
        while v.k < (9 if small else 12):
            fs = v.for_sale(); cut = fs + 1 if small else 3
            q = fs - fs // cut if fs > cut else fs
            do(('adv', 10 + rd)); do(('sale', q, min(q, 10**15 + rd))); do(('dep', 2, 2**60 if small else 2**40)); rd += 1
        for o in [('adv', 77), ('award', 2**62 + 1), ('claim', 0), ('claim', 1), ('wd', 2, 2**62), ('wd', 0, 1),
                  ('wd', 1, 1), ('claim', 2)]: do(o)
    S['scales'] = (build([('dep', 0, 2**62), ('dep', 1, 1)], 3, scales), 3)
    # 3.4 and D6.2: one sale crosses three scales while both stakes still hold
    # shares, and their time reads T three scales later.
    S['old_stake_time'] = ([('dep', 1, 10**12), ('adv', 100), ('sale', 10**12 - 1001, 5), ('dep', 0, 2**62),
                            ('adv', 50), ('sale', 2**62 + 1001 - 4, 10**6), ('adv', 1000), ('award', 10**12),
                            ('claim', 0), ('wd', 0, 2**62), ('wd', 1, 2**62), ('claim', 1)], 2)
    S['one_share'] = ([('dep', i, 1) for i in range(4)] + [('adv', 1), ('sale', 3, 2), ('adv', 2), ('wd', 0, 1),
                      ('dep', 0, 1), ('adv', 3), ('sale', 1, 1), ('adv', 4), ('award', 5), ('claim', 1), ('wd', 2, 1),
                      ('wd', 3, 1), ('wd', 1, 1), ('wd', 0, 1), ('claim', 0), ('claim', 2), ('claim', 3)], 4)
    # Two resets with empty time between them, re-entry on a stale snapshot, and
    # an award after the last owner left: scores and L survive every reset.
    S['reset'] = ([('adv', 30), ('dep', 0, 10), ('dep', 1, 7), ('adv', 40), ('sale', 8, 5), ('adv', 5), ('wd', 0, 100),
                   ('adv', 6), ('wd', 1, 100), ('adv', 1000), ('dep', 2, 50), ('adv', 7), ('sale', 49, 3), ('wd', 2, 1),
                   ('adv', 8), ('dep', 0, 5), ('adv', 10), ('wd', 0, 5), ('award', 1_000_003), ('claim', 0),
                   ('claim', 1), ('claim', 2)], 3)
    S['claim_timing'] = ([('dep', 0, 1), ('dep', 1, 2), ('adv', 10), ('sale', 2, 2), ('claim', 0), ('adv', 20),
                          ('claim', 0), ('claim', 1), ('adv', 30), ('wd', 1, 1), ('claim', 1), ('award', 300),
                          ('claim', 0), ('claim', 0), ('wd', 0, 1), ('claim', 1), ('claim', 0)], 2)
    # Ownerless inventory earns nothing: through the long second interval U is
    # 10^4 times the owned inventory, and the owner still earns that interval.
    S['ownerless_majority'] = ([('dep', 0, 1), ('dep', 1, 10**4), ('adv', 1), ('sale', 10**4, 10**3), ('wd', 1, 1),
                                ('adv', 10**12), ('award', 10**15), ('claim', 0), ('claim', 1)], 2)
    # The average owned inventory stays below 10^18 fine units: the side is frozen
    # with a zero pot, and a side that never had a deposit is frozen without L.
    S['below_floor'] = ([('dep', 0, 1), ('dep', 1, 2*10**18-1), ('sale', 2*10**18-1, 1), ('wd', 1, 1),
                         ('adv', 10**6), ('award', 0), ('claim', 0), ('claim', 1)], 2)
    S['never_used'] = ([('adv', 100), ('award', 0)], 1)
    S['early_exit_reentry'] = ([('adv', 3), ('dep', 0, 100), ('adv', 50), ('dep', 1, 300), ('adv', 25), ('wd', 0, 100),
                                ('adv', 400), ('sale', 150, 140), ('adv', 60), ('dep', 0, 40), ('adv', 15), ('dep', 1, 2),
                                ('adv', 5), ('award', 77_777), ('wd', 1, 1), ('claim', 0), ('claim', 1), ('wd', 0, 40),
                                ('wd', 1, 1000), ('claim', 1), ('claim', 0)], 2)
    # A deposit at the last instant before the close earns nothing.
    S['last_instant'] = ([('dep', 0, 10), ('adv', 0), ('adv', 1000), ('dep', 1, 10**9), ('adv', 0),
                          ('award', 10**9 + 7), ('claim', 1), ('claim', 0), ('wd', 1, 10**9), ('wd', 0, 10)], 2)
    S['empty_time'] = ([('adv', 500), ('adv', 0), ('dep', 0, 3), ('adv', 20), ('wd', 0, 3), ('adv', 10**6), ('dep', 1, 4),
                        ('adv', 30), ('award', 1234), ('claim', 0), ('claim', 1), ('wd', 1, 4), ('claim', 1)], 2)
    if not small:
        # Product-rounding losses persist after the large deposit exits.
        S['large_exit'] = ([('dep', 0, 1), ('dep', 1, D)] + [('adv', 1000), ('sale', D // 300, 1)] * 200 +
                           [('wd', 1, D), ('adv', 10**6), ('award', 2**62 - 1), ('claim', 0), ('claim', 1)], 2)
    return S

def lifetime(ops, nst, claims=True):
    """What TestVaultSideModelClaimTiming compares: per stake the shares withdrawn
    plus the whole shares held, and the collateral paid plus pending, the unclaimed
    gain and the unrealized reward; then what no stake receives."""
    v = IntSide(); st = [Stake() for _ in range(nst)]; shares = [0] * nst; cash = [0] * nst
    for op in ops:
        if op[0] == 'claim' and not claims: continue
        out = apply(v, st, op)
        if op[0] == 'wd': shares[op[1]] += out
        if op[0] == 'claim': cash[op[1]] += out
    res = []
    for i, s in enumerate(st):
        res += [shares[i] + v.compounded(s), cash[i] + s.pending + v.gain(s) + v.reward(s)]
    return res + [v.D - sum(v.compounded(s) for s in st), v.coll - sum(v.gain(s) for s in st),
                  v.held - sum(v.reward(s) for s in st)]

GNO_TAIL = """
func modelU(s string) *uint256.Uint { return math.ParseDecimal(s) }

func modelEq(t *testing.T, ctx, label string, got *uint256.Uint, want string) {
	if got.String() != want {
		t.Helper()
		t.Fatalf("%s: %s got %s want %s", ctx, label, got.String(), want)
	}
}

func modelStakes(n int) []*sideStake {
	st := make([]*sideStake, n)
	for i := range st {
		st[i] = newSideStake()
	}
	return st
}

// modelApply runs one operation line. It returns the shares a withdrawal paid
// or the collateral a claim paid, and the panic of an unexpected abort. With
// claims false it skips claims.
func modelApply(v *vaultSide, st []*sideStake, f []string, claims bool) (out *uint256.Uint, failure string) {
	out = zero()
	defer func() {
		if r := recover(); r != nil {
			failure = "abort"
			if s, ok := r.(string); ok {
				failure = s
			}
		}
	}()
	idx, _ := strconv.Atoi(f[1])
	switch f[0] {
	case "dep":
		v.deposit(st[idx], modelU(f[2]))
	case "wd":
		out = v.withdraw(st[idx], modelU(f[2]))
	case "claim":
		if claims {
			v.claim(st[idx])
			out = st[idx].pending
			st[idx].pending = zero()
		}
	case "sale":
		v.sale(modelU(f[1]), modelU(f[2]))
	case "adv":
		dt, _ := strconv.ParseInt(f[1], 10, 64)
		v.advance(dt)
	case "award":
		v.award(modelU(f[1]))
	}
	return out, ""
}

func TestVaultSideModel(t *testing.T) {
	for name, c := range vaultSideModelCases {
		v := newVaultSide()
		st := modelStakes(c.n)
		for li, line := range c.lines {
			f := strings.Split(line, " ")
			ctx := name + " op " + strconv.Itoa(li) + " " + line
			out, failure := modelApply(v, st, f, true)
			if failure != "" {
				t.Fatalf("%s: unexpected abort: %s", ctx, failure)
			}
			e := f[3:]
			modelEq(t, ctx, "D", v.total, e[0])
			modelEq(t, ctx, "P", v.product, e[1])
			if strconv.FormatUint(v.scale, 10) != e[2] {
				t.Fatalf("%s: scale %d want %s", ctx, v.scale, e[2])
			}
			modelEq(t, ctx, "S", v.sumAt(v.scale), e[3])
			modelEq(t, ctx, "collateral", v.collateral, e[4])
			modelEq(t, ctx, "out", out, e[5])
			if strconv.Itoa(v.deposits) != e[6] {
				t.Fatalf("%s: deposits %d want %s", ctx, v.deposits, e[6])
			}
			modelEq(t, ctx, "U", v.unowned, e[7])
			modelEq(t, ctx, "for sale", v.forSale(), e[8])
			modelEq(t, ctx, "L", v.exposure(), e[9])
			rewards := make([]*uint256.Uint, len(st))
			unrealized := zero()
			for i := range st {
				rewards[i] = v.reward(st[i])
				unrealized = math.Add(unrealized, rewards[i])
			}
			held := v.budgetRemaining()
			if held.Lt(unrealized) {
				t.Fatalf("%s: budget %s below the unrealized rewards %s", ctx, held.String(), unrealized.String())
			}
			modelEq(t, ctx, "budget beyond rewards", math.Sub(held, unrealized), e[10])
			for i := range st {
				b := 11 + 5*i
				si := strconv.Itoa(i)
				modelEq(t, ctx, "fine "+si, v.compoundedFine(st[i]), e[b])
				modelEq(t, ctx, "gain "+si, v.gain(st[i]), e[b+1])
				modelEq(t, ctx, "owed "+si, math.Add(st[i].pending, rewards[i]), e[b+2])
				modelEq(t, ctx, "claimed "+si, st[i].claimed, e[b+3])
				modelEq(t, ctx, "score "+si, v.score(st[i]), e[b+4])
			}
		}
	}
}

// modelLifetime replays a case, with or without its claims, and returns what
// each stake receives over its life: the shares withdrawn plus the whole shares
// it holds, and the collateral paid plus pending, the unclaimed gain and the
// unrealized reward. The last three values are what no stake receives: the
// shares, the sale collateral and the budget left in the side.
func modelLifetime(t *testing.T, name string, n int, lines []string, claims bool) []*uint256.Uint {
	v := newVaultSide()
	st := modelStakes(n)
	got := make([]*uint256.Uint, 2*n)
	for i := range got {
		got[i] = zero()
	}
	for li, line := range lines {
		f := strings.Split(line, " ")
		out, failure := modelApply(v, st, f, claims)
		if failure != "" {
			t.Fatalf("%s op %d %s: unexpected abort: %s", name, li, line, failure)
		}
		idx, _ := strconv.Atoi(f[1])
		switch f[0] {
		case "wd":
			got[2*idx] = math.Add(got[2*idx], out)
		case "claim":
			got[2*idx+1] = math.Add(got[2*idx+1], out)
		}
	}
	whole, gains, rewards := zero(), zero(), zero()
	for i := range st {
		w, g, r := v.compounded(st[i]), v.gain(st[i]), v.reward(st[i])
		got[2*i] = math.Add(got[2*i], w)
		got[2*i+1] = math.Add(got[2*i+1], math.Add(st[i].pending, math.Add(g, r)))
		whole, gains, rewards = math.Add(whole, w), math.Add(gains, g), math.Add(rewards, r)
	}
	return append(got, math.Sub(v.total, whole), math.Sub(v.collateral, gains), math.Sub(v.budgetRemaining(), rewards))
}

// TestVaultSideModelClaimTiming replays every case once more without its
// claims. A claim changes nothing but the collateral already earned (VAULT-SPEC
// 3.6), so every stake and the side end with the same lifetime values.
func TestVaultSideModelClaimTiming(t *testing.T) {
	for name, c := range vaultSideModelCases {
		with := modelLifetime(t, name, c.n, c.lines, true)
		without := modelLifetime(t, name, c.n, c.lines, false)
		for i := range with {
			if !with[i].Eq(without[i]) {
				t.Fatalf("%s: lifetime value %d is %s with claims and %s without", name, i,
					with[i].String(), without[i].String())
			}
		}
	}
}
"""

def emit_gno(S, path):
    out = ['// Code generated by tools/vault_side_model.py. DO NOT EDIT.',
           '// Regenerate with: python3 tools/vault_side_model.py',
           '// Replays deterministic operation sequences on one vault side and checks every',
           '// value against the independent integer model of docs/VAULT-SPEC.md sections 2',
           '// to 4 and D6, then replays each sequence without its claims.',
           '', 'package router', '', 'import (', '\t"strconv"', '\t"strings"', '\t"testing"', '',
           '\t"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"', '\t"gno.land/p/onbloc/uint256/v0"', ')', '',
           '// A line holds an operation and its two arguments, then D, P, the scale, S at',
           '// the scale, the sale collateral held, the shares or collateral paid, the',
           '// deposit count, U, the shares for sale, L and the budget held beyond the',
           '// unrealized rewards, then per stake its deposit in fine units, gain, pending',
           '// plus unrealized reward, claimed collateral and score.',
           'var vaultSideModelCases = map[string]struct {\n\tn     int\n\tlines []string\n}{']
    stats = {}
    for name, (ops, n) in S.items():
        assert lifetime(ops, n, True) == lifetime(ops, n, False), name
        out.append('\t"%s": {%d, []string{' % (name, n))
        out += ['\t\t"%s",' % l for l in run(ops, n, stats, True)]
        out.append('\t}},')
    out.append('}')
    open(path, 'w').write('\n'.join(out) + GNO_TAIL)
    return stats

def split(B, Ly, Ln, H, p):
    """D6.4: the YES pot, the NO pot, the unallocated rest, and which sides qualify.
    The averages come before the weights, so no product of L and a weight forms."""
    p = min(max(p, 1), 9999)
    Ay, An = (Ly // H, Ln // H) if H else (0, 0)
    qy, qn = Ay >= MIN_AVG, An >= MIN_AVG
    if qy and qn:
        wy, wn = Ay * p, An * (10000 - p)
        assert wy < 2**196 and wn < 2**196   # section 4
        y = B * wy // (wy + wn)
        return y, B - y, 0, qy, qn
    return (B, 0, 0, qy, qn) if qy else (0, B, 0, qy, qn) if qn else (0, 0, B, qy, qn)

class Market:
    """Two sides on one clock and one budget, settled by D6.4."""
    def __init__(m, nst):
        m.sides = [IntSide(), IntSide()]; m.st = [[Stake() for _ in range(nst)] for _ in range(2)]
        m.H = 0; m.rest = None
        m.shares = [[0] * nst for _ in range(2)]; m.cash = [[0] * nst for _ in range(2)]
    def apply(m, op):
        if op[0] == 'adv':
            for v in m.sides: v.advance(op[1])
            m.H += op[1]
        elif op[0] == 'settle':
            y, n, m.rest, qy, qn = split(op[1], m.sides[0].L, m.sides[1].L, m.H, op[2])
            assert y + n + m.rest == op[1] and (qy or not y) and (qn or not n)
            m.sides[0].award(y); m.sides[1].award(n)
        else:
            s, sop = op[0], op[1:]
            out = apply(m.sides[s], m.st[s], sop)
            if sop[0] == 'wd': m.shares[s][sop[1]] += out
            if sop[0] == 'claim': m.cash[s][sop[1]] += out
    def view(m, B=10**18 + 3, p=4321):
        """Every owner's lifetime shares and collateral on each side, and the
        treasury's shares, sale collateral and budget, if every owner exited and
        claimed now. Before the settlement it settles budget B at price p in
        thought, with the same floors."""
        pots = [v.pot for v in m.sides]; rest = m.rest
        if rest is None:
            y, n, rest, _, _ = split(B, m.sides[0].L, m.sides[1].L, m.H, p); pots = [y, n]
        res = [rest]
        for s, v in enumerate(m.sides):
            pot = pots[s]; held = v.held if v.pot is not None else pot; left = held
            for i, st in enumerate(m.st[s]):
                r = v.reward(st) if v.pot is not None else (pot * v.score(st) // v.L if v.L else 0)
                whole, g = v.compounded(st), v.gain(st); left -= r
                res.append((m.shares[s][i] + whole, m.cash[s][i] + st.pending + g + r))
            res.append((v.D - sum(v.compounded(st) for st in m.st[s]), v.coll - sum(v.gain(st) for st in m.st[s]), left))
        return res

def market_seq(seed, n, nst):
    """Trading on both sides with shared time, the close, one settlement that
    awards both sides, then exits. Seeds ending in 0 trade only YES and seeds
    ending in 1 only NO, so one side qualifies; in seeds ending in 2 no time
    passes, so neither does. A tape has at most n operations, as in rnd_seq."""
    r = random.Random(seed); m = Market(nst); ops = []; big = seed % 2 == 0; mode = seed % 10
    close_at = r.randrange(n // 2, n); settle_at = r.randrange(close_at, n); idle = 0
    while len(ops) < n and idle < 1000:
        closed = len(ops) >= close_at
        if closed and m.rest is None and (len(ops) >= settle_at or idle > 100):
            op = ('settle', budget(r), r.choice([5000, r.randrange(0, 10001)]))
        else:
            s = mode if mode < 2 else r.randrange(2)
            sop = side_op(r, m.sides[s], m.st[s], closed, big, False, m.H)
            op = None if sop is None or sop[0] == 'adv' and mode == 2 else sop if sop[0] == 'adv' else (s,) + sop
        if op is None:
            idle += 1; continue
        idle = 0; m.apply(op); ops.append(op)
    return ops

def timing_stats(nseeds=200, n=1500, nst=5):
    """Compare lifetime receipts on two sides, including the treasury.

    Measure shares and collateral separately. Every prefix can be the last
    operation before every owner exits and claims; before the settlement the view
    settles a fixed budget in thought. The base tape has no claims; the test copy
    adds a claim at about one operation in 25. Tapes end early when nothing is
    left to withdraw or claim, so 'operations' counts the operations replayed.
    """
    stats = dict(sequences=0, operations=0, extra_claims=0, settlements=0, both_qualify=0, one_qualifies=0,
                 none_qualifies=0, one_share_closes=0, subshare_closes=0, rewards_after_exit=0)
    for seed in range(100, 100 + nseeds):
        ops = market_seq(seed, n, nst)
        r = random.Random(7919 + seed)
        extras = {j: (r.randrange(2), r.randrange(nst)) for j in r.sample(range(len(ops)), max(1, len(ops) // 25))}
        base, test = Market(nst), Market(nst)
        for j, op in enumerate(ops):
            if op[0] == 'settle':
                stats['settlements'] += 1
                q = [qualifies(v, base.H) for v in base.sides]
                stats[['none_qualifies', 'one_qualifies', 'both_qualify'][sum(q)]] += 1
                stats['one_share_closes'] += sum(v.D == 1 for v in base.sides)
                stats['subshare_closes'] += sum(0 < v.owned() < FINE for v in base.sides)
            base.apply(op); test.apply(op)
            if op[0] == 'settle':
                stats['rewards_after_exit'] += sum(1 for v, sts in zip(base.sides, base.st)
                                                   for s in sts if not s.d and v.reward(s))
            if j in extras:
                s, i = extras[j]; v, stake = test.sides[s], test.st[s][i]
                if stake.pending or v.gain(stake) or v.reward(stake):
                    test.apply((s, 'claim', i)); stats['extra_claims'] += 1
            a, b = base.view(), test.view()
            if a != b:
                raise AssertionError((seed, j, op, a, b))
        stats['operations'] += len(ops); stats['sequences'] += 1
    if nseeds >= 50:
        assert stats['extra_claims'] and stats['both_qualify'] and stats['one_qualifies'] and stats['rewards_after_exit']
    return stats

def long_stats(nseeds=200, n=1500):
    stats = {}
    for seed in range(100, 100 + nseeds):
        run(rnd_seq(seed, n, 5, big=seed % 2 == 0), 5, stats, False)
    if nseeds >= 50 and n >= 1500: assert stats['awards'] > 0 and stats['resets'] > 0
    return stats

def show(name, s):
    print(name, {k: (float(x) if isinstance(x, F) else x) for k, x in s.items()})

if __name__ == '__main__':
    if sys.argv[1:] == ['--timing']:
        s = timing_stats(); show('claim timing, %d two-sided tapes, %d operations' % (s['sequences'], s['operations']), s)
    elif len(sys.argv) > 2 and sys.argv[1] == '--full':
        full = emit_gno(scenarios(), sys.argv[2]); show('full scenarios, %d operations' % full['ops'], full)
        stats = long_stats(); show('long random, 200 tapes of at most 1500, %d operations' % stats['ops'], stats)
        skew = {}; run(skewed_seq(2563, 6005), 3, skew, False)
        show('ownerless majority after 2000 sales and refills, %d operations' % skew['ops'], skew)
    else:
        emit_gno(scenarios(small=True), 'r/gaze/router/vaultside_model_test.gno')
