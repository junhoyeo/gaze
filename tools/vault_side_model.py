#!/usr/bin/env python3
"""Independent model of one vault side (docs/VAULT-SPEC.md sections 2 to 4) and
the generator of r/gauge/router/vaultside_model_test.gno.

The clean-room reviewer wrote this model from the specification text only. It
has two forms:
  IntSide   - the integer rules of section 3, with every floor as written.
  ExactSide - the ideal values with fractions.Fraction (section 2), on the real
              integer D (unowned dust shrinks like a stake that nobody holds).
It checks that integer deposits never exceed their exact values, that U is a
lower bound on exact ownerless inventory, that gains fit in
the collateral held, that P stays in [10^27, 10^36], and that the gain cap never
binds.

Regenerate the repository test from the repository root:
    python3 tools/vault_side_model.py
This writes r/gauge/router/vaultside_model_test.gno (the small scenario set).
For the full scenario set and the error statistics, write elsewhere:
    python3 tools/vault_side_model.py --full /tmp/vaultside_full_test.gno
Copy the full output in place of the small test in a detached checkout to replay it.
Run the independent claim-timing property with --timing. The --full run also
compares each gain-only shortfall with the separate section 3.8 bounds using exact
rationals. A bound violation fails the run.
"""
from fractions import Fraction as F
import random, sys

P0, PMIN, SF = 10**36, 10**27, 10**9
FINE = 10**36
MIN_OWNED = 10**18
U256 = 2**256

class Abort(Exception): pass

def chk(x):
    if not (0 <= x < U256): raise Abort("overflow")
    return x

class Stake:
    def __init__(s):
        s.d = 0; s.Pt = P0; s.St = 0; s.kt = 0; s.pending = 0; s.claimed = 0

class IntSide:
    def __init__(v):
        v.D = 0; v.U = 0; v.P = P0; v.k = 0; v.S = {0: 0}; v.coll = 0; v.n = 0; v.cap_bound = False
    def s(v, k): return v.S.get(k, 0)
    def for_sale(v): return v.D - 1 if (v.n > 0 and v.D > 0) else 0
    def owned(v): return v.D * FINE - v.U
    def _gain_add(v, E, ds):
        if v.D == 0: raise Abort("gain on empty side")
        v.S[v.k] = chk(v.s(v.k) + ds)
        v.coll = chk(v.coll + E)
    def sale(v, Q, E):
        if not (0 < Q <= v.for_sale()): raise Abort("bad Q")
        v._gain_add(E, v.P * E // v.D)
        v.U = v.U * (v.D - Q) // v.D
        num = chk(v.P * (v.D - Q))
        while num // v.D < PMIN:
            num = chk(num * SF); v.k += 1; v.S.setdefault(v.k, 0)
        v.P = num // v.D
        if v.P == 0: raise Abort("P zero")
        v.D -= Q
    def gain_only(v, E):
        if v.n == 0 or v.owned() < MIN_OWNED: raise Abort("gain on a side without deposits")   # 3.3 as amended
        v._gain_add(E, v.P * E * FINE // v.owned())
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
    def claim(v, st):
        g = v.gain(st); st.claimed += g; v.coll -= g
        payout = st.pending + g; st.pending = 0
        return payout
    def settle(v, st):
        g = v.gain(st); st.pending += g; v.coll -= g
        st.claimed = 0; st.d = v.fine(st); st.Pt = v.P; st.St = v.s(v.k); st.kt = v.k
    def finish(v, st, was):
        act = st.d != 0
        if act and not was: v.n += 1
        if was and not act:
            v.n -= 1
            if v.n == 0: v.U = v.D * FINE; v.P = P0; v.k = 0; v.S = {0: 0}
    def deposit(v, st, a):
        was = st.d != 0; v.settle(st); st.d += a * FINE; v.D = chk(v.D + a); v.finish(st, was)
    def withdraw(v, st, a):
        was = st.d != 0; v.settle(st); whole = st.d // FINE; out = min(a, whole); st.d -= out * FINE; v.D -= out
        if out == whole: v.U += st.d; st.d = 0
        v.finish(st, was); return out

class ExactSide:
    """Direct proportional allocation; no product, scale, sum or snapshot.
    x and U are measured in fine units. A full exit releases the entire exact
    residual, including any discrepancy between the integer and exact stakes.
    Both ledgers use the same actual whole-share cash flows and removals.
    """
    def __init__(e, n, rewards=True):
        e.rewards = rewards
        e.x = [F(0)] * n; e.y = [F(0)] * n; e.paid = [F(0)] * n; e.U = F(0)
    def sale(e, D, Q, E):
        f = F(D - Q, D); e.U *= f
        for i, x in enumerate(e.x):
            if e.rewards: e.y[i] += x * E / (D * FINE)
            e.x[i] *= f
    def gain(e, E):
        owned = sum(e.x)
        if owned < MIN_OWNED: return False
        if e.rewards:
            for i, x in enumerate(e.x):
                if x: e.y[i] += x * E / owned
        return True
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

def run(ops, nst, stats, emit):
    v = IntSide(); ex = ExactSide(nst, rewards=emit); st = [Stake() for _ in range(nst)]
    received = 0; paid_coll = [0] * nst; lines = []
    events = sales = lifetime_sales = budgets = d_max = 0
    for op in ops:
        was_active = v.n > 0
        kind = op[0]; out = 0; aborted = False; want_abort = op[-1] == 'abort'
        try:
            if kind == 'dep':
                i, a = op[1], op[2]; v.deposit(st[i], a); ex.x[i] += a * FINE
            elif kind == 'wd':
                i, a = op[1], op[2]; out = v.withdraw(st[i], a); ex.x[i] -= out * FINE
                if not st[i].d: ex.remove(i)
            elif kind == 'claim':
                i = op[1]; out = v.claim(st[i]); paid_coll[i] += out; ex.claim(i)
            elif kind == 'sale':
                Dold = v.D; v.sale(op[1], op[2]); ex.sale(Dold, op[1], op[2])
                assert PMIN <= v.P <= P0, v.P
            elif kind == 'gain':
                E = op[1]; previous_sum = v.s(v.k); v.gain_only(E)
                if not ex.gain(E):
                    stats['ideal_ineligible'] = stats.get('ideal_ineligible', 0)+1
                budgets += int(E > 0)
                owned = v.owned(); ds = v.s(v.k) - previous_sum
                stake_weight = sum(F(s.d, s.Pt * SF**(v.k-s.kt)) for s in st
                                   if s.d and v.k-s.kt <= 8)
                mass = stake_weight * v.P
                gap = owned - mass
                old = sum(1 for s in st if s.d and v.k-s.kt > 8)
                gap_limit = events + old + F(sales * d_max * FINE, PMIN)
                expected = mass * E / owned
                allocated = stake_weight * ds / FINE
                measure(stats, 'gap', gap, gap_limit)
                measure(stats, 'dilution', E - expected, gap_limit * E / owned)
                measure(stats, 'index', expected - allocated, stake_weight / FINE)
                stats['gain_events'] = stats.get('gain_events', 0)+1
                if v.U >= 10**9 * owned: stats['skewed_gains'] = stats.get('skewed_gains', 0)+1
                upd(stats, 'max_ownerless_ratio', F(v.U, owned))
        except Abort:
            aborted = True
            if not want_abort: raise
        assert aborted == want_abort, op
        if not aborted:
            sales += int(kind == 'sale'); lifetime_sales += int(kind == 'sale')
            events += int(kind in ('sale', 'dep', 'wd'))
            if was_active and not v.n: events = sales = 0
            d_max = v.D if was_active and not v.n else max(d_max, v.D)
        # Only a sale or gain can change earnings since a snapshot. Include
        # every later scale, even those omitted by the eight-scale read.
        if not aborted and kind in ('sale', 'gain'):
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
        assert budgets <= 1
        assert max(v.S.values()) < 2**243 + lifetime_sales * 2**120
        if not aborted and kind == 'sale': assert op[2] <= op[1]
        if not aborted and kind in ('sale', 'gain'): received += op[-1]
        assert received == v.coll + sum(s.pending for s in st) + sum(paid_coll), op
        comp = [v.compounded(s) for s in st]; gn = [v.gain_uncapped(s) for s in st]
        assert sum(comp) <= v.D, (op, comp, v.D)
        assert sum(gn) <= v.coll, (op, gn, v.coll)   # sum gains + pending <= collateral received - paid
        assert not v.cap_bound
        true_owned = sum(ex.x)
        assert true_owned + ex.U == v.D * FINE
        assert 0 <= v.U <= ex.U and true_owned <= v.owned()
        for i in range(nst):
            assert 0 <= v.fine(st[i]) <= ex.x[i]
            if not emit: continue
            cs = ex.x[i] / FINE - comp[i]; cc = ex.paid[i] + ex.y[i] - (gn[i] + st[i].pending + paid_coll[i])
            upd(stats, 'cum_sh_max', cs); upd(stats, 'cum_coll_max', cc); upd(stats, 'cum_coll_min', cc, min)
        upd(stats, 'max_scale', v.k); stats['ops'] = stats.get('ops', 0) + 1
        upd(stats, 'max_S_bits', max(x.bit_length() for x in v.S.values()))
        upd(stats, 'min_P', v.P, min)
        if emit:
            a1 = op[1] if len(op) > 1 and op[1] != 'abort' else 0
            a2 = op[2] if len(op) > 2 and op[2] != 'abort' else 0
            e = [v.D, v.P, v.k, v.s(v.k), v.coll, out, v.n, int(aborted), v.U]
            for i in range(nst): e += [v.fine(st[i]), v.gain(st[i]), st[i].pending, st[i].claimed]
            lines.append(' '.join(str(x) for x in [kind, a1, a2] + e))
    return lines

def apply(v, st, op):
    k = op[0]
    if k == 'dep': v.deposit(st[op[1]], op[2])
    elif k == 'wd': v.withdraw(st[op[1]], op[2])
    elif k == 'claim': v.claim(st[op[1]])
    elif k == 'sale': v.sale(op[1], op[2])
    elif k == 'gain': v.gain_only(op[1])

def skewed_seq(seed, n):
    """A floor-share side with a small continuing stake among ownerless dust.
    Cycle an independent third depositor through trades before one close.
    """
    r = random.Random(seed); major = r.randrange(10**9, 10**11)
    ops = [('dep', 0, 1), ('dep', 1, major), ('sale', major, major//2), ('wd', 1, 1)]
    while len(ops)+3 < n:
        refill = r.randrange(5_000, 20_000)
        ops += [('dep', 2, refill), ('sale', 1, 1), ('wd', 2, refill)]
    ops.append(('gain', r.randrange(10**15, 2**62)))
    while len(ops) < n: ops.append(('wd', len(ops)%3, 1))
    return ops

def rnd_seq(seed, n, nst, big=False, with_claims=True):
    if seed % 50 == 0 and n >= 1500:
        return skewed_seq(seed, n)
    r = random.Random(seed); v = IntSide(); st = [Stake() for _ in range(nst)]; ops = []
    budget_at = r.randrange(n//2, n) if n > 1 else 0
    distributed = False
    while len(ops) < n:
        c = r.randrange(10); i = r.randrange(nst)
        if not distributed and len(ops) >= budget_at and v.n and v.owned() >= MIN_OWNED:
            op = ('gain', r.choice([1, r.randrange(1, 10**12), r.randrange(1, 2**62)])); distributed = True
        elif c < 3 and not distributed:
            a = r.choice([1, r.randrange(1, 1000), r.randrange(1, 10**12), r.randrange(1, 2**62 if big else 10**15)])
            if v.D + a >= 2**63: continue
            op = ('dep', i, a)
        elif c < 5 or distributed:
            cp = v.compounded(st[i]); op = ('wd', i, r.choice([max(cp,1), max(cp//2,1), cp+7, 1]))
        elif c < 8:
            fs = v.for_sale()
            if fs == 0: continue
            q = max(1, min(fs, r.choice([fs, fs, 1, r.randrange(1, fs + 1), fs - fs // 1000])))
            op = ('sale', q, r.choice([0, 1, q, r.randrange(q+1)]))
        else:
            if not with_claims or not (st[i].pending or v.gain(st[i])): continue
            op = ('claim', i)
        apply(v, st, op); ops.append(op)
    return ops

def build(prefix, nst, body):
    v = IntSide(); st = [Stake() for _ in range(nst)]; ops = []
    def do(o):
        apply(v, st, o); ops.append(o)
    for o in prefix: do(o)
    body(v, do)
    return ops

def scenarios(small=False):
    nr = 5 if small else 400
    S = {'random_a': (rnd_seq(1, nr, 4), 4), 'random_big': (rnd_seq(2, nr, 4, big=True), 4)}
    D = 2**62 - 12345
    S['large'] = ([('dep', 0, D - 3), ('dep', 1, 3), ('sale', D - 1, D - 1), ('gain', 2**62 - 1),
                   ('wd', 1, 10), ('wd', 0, 2**62), ('claim', 0), ('dep', 2, 2**62 - 1), ('sale', 2**62 - 1, 5),
                   ('wd', 2, 2**62)], 3)
    def dust(v, do):
        for rd in range(4 if small else 34):
            do(('sale', v.for_sale(), min(v.for_sale(), 1_000_003 + rd))); do(('dep', rd % 3, 1_000_000))
            if rd % (15 if small else 5) == 4: do(('claim', (rd + 1) % 3))
        for i in range(3): do(('wd', i, 2**62))
    S['dust_refill'] = (build([('dep', 0, 1_000_000), ('dep', 1, 1_000_000)], 3, dust), 3)
    def turn(v, do):
        for rd in range(3 if small else 40):
            h = v.D // 2; do(('sale', h, h//2 + rd)); do(('dep', rd % 2, h))
            assert v.for_sale() == v.D - 1
        do(('wd', 0, 2**62)); do(('wd', 1, 2**62))
    S['turnover'] = (build([('dep', 0, 10**12), ('dep', 1, 777)], 2, turn), 2)
    def scales(v, do):
        rd = 0
        while v.k < (9 if small else 12):
            fs = v.for_sale(); cut = fs + 1 if small else 3
            do(('sale', fs - fs // cut if fs > cut else fs, min(fs - fs // cut if fs > cut else fs, 10**15 + rd))); do(('dep', 2, 2**60 if small else 2**40)); rd += 1
        for o in [('claim', 0), ('claim', 1), ('wd', 2, 2**62), ('wd', 0, 1), ('wd', 1, 1)]: do(o)
    S['scales'] = (build([('dep', 0, 2**62), ('dep', 1, 1)], 3, scales), 3)
    # 3.4 as amended: one sale crosses three scales and the stake still holds shares, then a gain-only event
    S['old_stake_gain'] = ([('dep', 1, 10**12), ('sale', 10**12 - 1001, 5), ('dep', 0, 2**62),
                            ('sale', 2**62 + 1001 - 4, 10**6), ('gain', 10**12), ('claim', 0),
                            ('wd', 0, 2**62), ('wd', 1, 2**62)], 2)
    S['one_share'] = ([('dep', i, 1) for i in range(4)] + [('sale', 3, 2), ('wd', 0, 1), ('dep', 0, 1), ('sale', 1, 1),
                      ('gain', 5), ('claim', 1), ('wd', 2, 1), ('wd', 3, 1), ('wd', 1, 1), ('wd', 0, 1)], 4)
    S['reset'] = ([('sale', 1, 1, 'abort'), ('gain', 1, 'abort'), ('dep', 0, 10), ('dep', 1, 7), ('sale', 17, 1, 'abort'),
                   ('sale', 0, 1, 'abort'), ('sale', 8, 5), ('wd', 0, 100), ('wd', 1, 100), ('sale', 1, 1, 'abort'),
                   ('gain', 9, 'abort'), ('dep', 2, 50), ('sale', 49, 3), ('wd', 2, 1), ('wd', 2, 100), ('dep', 0, 5),
                   ('claim', 0), ('claim', 1)], 3)
    S['claim_timing'] = ([('dep', 0, 1), ('dep', 1, 2), ('sale', 2, 2),
                          ('claim', 0), ('claim', 0), ('gain', 300), ('claim', 0),
                          ('claim', 0), ('wd', 1, 1), ('claim', 1), ('wd', 0, 1)], 2)
    S['ownerless_majority'] = ([('dep', 0, 1), ('dep', 1, 10**10),
        ('sale', 10**10, 10**9), ('wd', 1, 1), ('gain', 10**15), ('claim', 0)], 2)
    S['below_gain_floor'] = ([('dep', 0, 1), ('dep', 1, 2*10**18-1),
        ('sale', 2*10**18-1, 1), ('wd', 1, 1), ('gain', 1, 'abort')], 2)
    if not small:
        # Product-rounding losses persist after the large deposit exits.
        S['large_exit'] = ([('dep', 0, 1), ('dep', 1, D)] +
                           [('sale', D // 300, 1)] * 200 +
                           [('wd', 1, D), ('gain', 2**62-1)], 2)
    return S

GNO_TAIL = """
func modelU(s string) *uint256.Uint { return math.ParseDecimal(s) }

func modelTry(fn func()) (aborted bool) {
	defer func() {
		if recover() != nil {
			aborted = true
		}
	}()
	fn()
	return false
}

func modelEq(t *testing.T, ctx, label string, got *uint256.Uint, want string) {
	if got.String() != want {
		t.Helper()
		t.Fatalf("%s: %s got %s want %s", ctx, label, got.String(), want)
	}
}

func TestVaultSideModel(t *testing.T) {
	for name, c := range vaultSideModelCases {
		v := newVaultSide()
		st := make([]*sideStake, c.n)
		for i := range st {
			st[i] = newSideStake()
		}
		for li, line := range c.lines {
			f := strings.Split(line, " ")
			ctx := name + " op " + strconv.Itoa(li) + " " + line
			idx, _ := strconv.Atoi(f[1])
			out := zero()
			aborted := false
			switch f[0] {
			case "dep":
				aborted = modelTry(func() { v.deposit(st[idx], modelU(f[2])) })
			case "wd":
				aborted = modelTry(func() { out = v.withdraw(st[idx], modelU(f[2])) })
			case "claim":
				v.claim(st[idx])
				out = st[idx].pending
				st[idx].pending = zero()
			case "sale":
				aborted = modelTry(func() { v.sale(modelU(f[1]), modelU(f[2])) })
			case "gain":
				aborted = modelTry(func() { v.gainOnly(modelU(f[1])) })
			}
			e := f[3:]
			if aborted != (e[7] == "1") {
				t.Fatalf("%s: aborted %v", ctx, aborted)
			}
			modelEq(t, ctx, "D", v.total, e[0])
			modelEq(t, ctx, "P", v.product, e[1])
			if strconv.FormatUint(v.scale, 10) != e[2] {
				t.Fatalf("%s: scale %d want %s", ctx, v.scale, e[2])
			}
			modelEq(t, ctx, "S", v.sumAt(v.scale), e[3])
			modelEq(t, ctx, "collateral", v.collateral, e[4])
			modelEq(t, ctx, "U", v.unowned, e[8])
			modelEq(t, ctx, "out", out, e[5])
			if strconv.Itoa(v.deposits) != e[6] {
				t.Fatalf("%s: deposits %d want %s", ctx, v.deposits, e[6])
			}
			for i := range st {
				b := 9 + 4*i
				modelEq(t, ctx, "fine "+strconv.Itoa(i), v.compoundedFine(st[i]), e[b])
				modelEq(t, ctx, "gain "+strconv.Itoa(i), v.gain(st[i]), e[b+1])
				modelEq(t, ctx, "pending "+strconv.Itoa(i), st[i].pending, e[b+2])
				modelEq(t, ctx, "claimed "+strconv.Itoa(i), st[i].claimed, e[b+3])
			}
		}
	}
}

func TestBudgetChecksParticipationAfterMerge(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Merge crosses the gain participation floor", 0)
	depositSide(cur, bob(), market, true, 1)
	depositSide(cur, carol(), market, true, 999_999_999)
	buyFromVault(cur, market, true, math.I64(999_999_999))
	exitSide(cur, market, carol(), true)
	// Keep two YES shares, almost all ownerless: each exiting provider has less than a share.
	depositSide(cur, carol(), market, true, 500_000_001)
	depositSide(cur, dave(), market, true, 500_000_000)
	depositSide(cur, erin(), market, true, 500_000_000)
	buyFromVault(cur, market, true, math.I64(1_500_000_000))
	for _, who := range []address{carol(), dave(), erin()} {
		exitSide(cur, market, who, true)
	}
	depositSide(cur, dave(), market, false, 1)
	v := getVault(market)
	eqUint(t, "YES before merge", v.yes.total, 2)
	if !v.yes.takesGains() {
		t.Fatalf("YES owned before merge: %s", v.yes.owned().String())
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100_000)
	FundBudget(cross(cur), market, 100_000)
	testing.SetOriginSend(chain.NewCoins())
	pamm.CloseMarket(cross(cur), market)
	before := v.no.collateral.Clone()
	distributed, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "pairs merged", merged, 1)
	eqUint(t, "NO after merge", v.no.total, 1)
	eqUint(t, "distributed", distributed, 100_001)
	if v.yes.takesGains() {
		t.Fatalf("YES owned after merge: %s", v.yes.owned().String())
	}
	if math.Sub(v.no.collateral, before).Lt(math.I64(100_000)) {
		t.Fatal("NO did not receive all budget")
	}
}
"""

def emit_gno(S, path):
    out = ['// Code generated by tools/vault_side_model.py. DO NOT EDIT.',
           '// Regenerate with: python3 tools/vault_side_model.py',
           '// Replays deterministic operation sequences on one vault side and checks every',
           '// value against the independent integer model of docs/VAULT-SPEC.md sections 2 to 4.',
           '', 'package router', '', 'import (', '\t"chain"', '\t"strconv"', '\t"strings"', '\t"testing"', '',
           '\t"gno.land/p/gauge/math"', '\t"gno.land/p/onbloc/uint256/v0"', '\t"gno.land/r/gauge/pamm"', ')', '',
           'var vaultSideModelCases = map[string]struct {\n\tn     int\n\tlines []string\n}{']
    stats = {}
    for name, (ops, n) in S.items():
        out.append('\t"%s": {%d, []string{' % (name, n))
        out += ['\t\t"%s",' % l for l in run(ops, n, stats, True)]
        out.append('\t}},')
    out.append('}')
    open(path, 'w').write('\n'.join(out) + GNO_TAIL)
    return stats

def timing_stats(nseeds=200, n=1500):
    """Compare lifetime receipts on one side, including the terminal sweep.

    Measure shares and collateral separately: for a winning side we also
    compare their sum (each residual winning share redeems for one coin).
    Every prefix can be the last operation before resolution and full exit.
    The base tape contains the non-claim operations in section 7 item 1.
    """
    stats = dict(sequences=0, operations=0, extra_claims=0, floor_budgets=0,
                 subshare_budgets=0, provider_max_delta=0, treasury_max_delta=0)

    def replay(ops, ns, extras):
        copies = [(IntSide(), [Stake() for _ in range(ns)], [0]*ns, [0]*ns)
                  for _ in range(2)]
        def advance(state, op):
            v, st, shares, cash = state
            if op[0] == 'wd':
                i = op[1]; shares[i] += v.withdraw(st[i], op[2])
            else:
                apply(v, st, op)

        def exit_view(state):
            v, st, shares, cash = state
            whole = [v.compounded(s) for s in st]
            gains = [v.gain_uncapped(s) for s in st]
            assert sum(whole) <= v.D and sum(gains) <= v.coll and not v.cap_bound
            return [(shares[i]+whole[i], cash[i]+st[i].pending+gains[i]) for i in range(ns)] + [
                    (v.D-sum(whole), v.coll-sum(gains))]

        for j, op in enumerate(ops):
            base, test = copies
            if op[0] == 'gain':
                stats['floor_budgets'] += int(base[0].D == 1)
                stats['subshare_budgets'] += int(0 < base[0].owned() < FINE)
            advance(base, op); advance(test, op)  # Any unexpected abort fails the replay.
            if j in extras:
                v, st, _, cash = test; i = extras[j]
                if st[i].pending or v.gain(st[i]):
                    cash[i] += v.claim(st[i]); stats['extra_claims'] += 1
            for i, (a, b) in enumerate(zip(exit_view(base), exit_view(test))):
                ds, dc = a[0]-b[0], a[1]-b[1]
                key = 'treasury_max_delta' if i == ns else 'provider_max_delta'
                stats[key] = max(stats[key], abs(ds), abs(dc), abs(ds+dc))
                assert a == b, (j, op, i, a, b)

    for seed in range(100, 100+nseeds):
        ops = rnd_seq(seed, n, 5, big=(seed % 2 == 0), with_claims=False)
        r = random.Random(7919 + seed)
        extras = {j: r.randrange(5) for j in r.sample(range(n), max(1,n//25))}
        replay(ops, 5, extras)
        stats['operations'] += n; stats['sequences'] += 1
    assert stats['extra_claims'] and stats['floor_budgets'] and stats['subshare_budgets']
    return stats


def long_stats(nseeds=200, n=1500):
    stats = {}
    for seed in range(100, 100 + nseeds):
        run(rnd_seq(seed, n, 5, big=seed % 2 == 0), 5, stats, False)
    if nseeds >= 50 and n >= 1500: assert stats['skewed_gains'] > 0
    return stats

def show(name, s):
    print(name, {k: (float(x) if isinstance(x, F) else x) for k, x in s.items()})

if __name__ == '__main__':
    if sys.argv[1:] == ['--timing']:
        s = timing_stats(); show('claim timing', s)
    elif len(sys.argv) > 2 and sys.argv[1] == '--full':
        full = emit_gno(scenarios(), sys.argv[2]); show('full scenarios', full)
        stats = long_stats(); show('long random (200 x 1500 ops)', stats)
        skew = {}; run(skewed_seq(2563, 6005), 3, skew, False)
        show('ownerless majority after 2000 sales and refills', skew)
    else:
        emit_gno(scenarios(small=True), 'r/gauge/router/vaultside_model_test.gno')
