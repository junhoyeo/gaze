package router

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

func dec(s string) *uint256.Uint {
	return math.ParseDecimal(s)
}

func eqDec(t *testing.T, label string, got *uint256.Uint, want string) {
	t.Helper()
	if !got.Eq(dec(want)) {
		t.Fatalf("%s: got %s, want %s", label, got.String(), want)
	}
}

// checkP fails unless P is in [10^27, 10^36].
func checkP(t *testing.T, v *vaultSide) {
	t.Helper()
	if v.product.Lt(sideMinP()) || v.product.Gt(sidePrecision()) {
		t.Fatalf("P out of range: %s", v.product.String())
	}
}

// uncappedGain is the unclaimed gain of 3.4 and 3.6 without the cap, so tests
// can show the cap never binds.
func uncappedGain(v *vaultSide, st *sideStake) *uint256.Uint {
	if st.amount.IsZero() {
		return zero()
	}
	g := math.Sub(v.sumAt(st.scale), st.sum)
	for j := uint64(1); j <= 8; j++ {
		g = math.Add(g, math.Div(v.sumAt(st.scale+j), pow10x9(j)))
	}
	return math.Sub(math.MulDiv(st.amount, g, math.Mul(st.product, sideFine())), st.claimed)
}

func TestVaultSideSaleAndGainByHand(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(100))
	v.deposit(b, math.I64(300))
	eqUint(t, "D", v.total, 400)
	eqUint(t, "for sale", v.forSale(), 399)

	// S += 10^36 * 1000 / 400; P = 10^36 * 300 / 400.
	v.sale(math.I64(100), math.I64(1000))
	eqDec(t, "S", v.sums[0], "2500000000000000000000000000000000000")
	eqDec(t, "P", v.product, "750000000000000000000000000000000000")
	eqUint(t, "D after sale", v.total, 300)
	eqUint(t, "a compounded", v.compounded(a), 75)
	eqUint(t, "b compounded", v.compounded(b), 225)
	eqUint(t, "a gain", v.gain(a), 250)
	eqUint(t, "b gain", v.gain(b), 750)
	eqUint(t, "collateral", v.collateral, 1000)

	out := v.withdraw(a, math.I64(1_000))
	eqUint(t, "a withdrawn", out, 75)
	eqUint(t, "a pending", a.pending, 250)
	eqUint(t, "collateral after a", v.collateral, 750)
	eqUint(t, "D after a", v.total, 225)
	if v.deposits != 1 {
		t.Fatalf("deposits: %d", v.deposits)
	}

	// b alone: 3 of 225 sold for 7. S += 7.5e35 * 7 / 225 (floor), so b's
	// gain is 750 + 6.999... and floors to 756.
	v.sale(math.I64(3), math.I64(7))
	eqUint(t, "b compounded after second sale", v.compounded(b), 222)
	eqUint(t, "b gain after second sale", v.gain(b), 756)
	v.settle(b)
	eqUint(t, "b pending", b.pending, 756)
	eqUint(t, "b settled deposit", math.Div(b.amount, sideFine()), 222)
	eqUint(t, "dust collateral", v.collateral, 1)
}

// fineSeconds returns n shares held for one second, in fine-unit seconds.
func fineSeconds(n int64) *uint256.Uint {
	return math.Mul(math.I64(n), sideFine())
}

// Share-time by hand (VAULT-SPEC D6.1, D6.2, D6.5): L adds the owned inventory
// times the seconds, each stake earns its compounded deposit times the seconds,
// and the award pays floor(pot * score / L) once per stake.
func TestVaultSideShareTimeByHand(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(100))
	v.deposit(b, math.I64(300))
	v.advance(10)
	eqUint(t, "L after 10 s", math.Div(v.exposure(), sideFine()), 4_000)
	eqUint(t, "a after 10 s", math.Div(v.score(a), sideFine()), 1_000)
	// A quarter of the side sells: both deposits hold three quarters.
	v.sale(math.I64(100), math.I64(1_000))
	v.advance(20)
	if !v.exposure().Eq(fineSeconds(10_000)) || !v.score(a).Eq(fineSeconds(2_500)) ||
		!v.score(b).Eq(fineSeconds(7_500)) {
		t.Fatalf("L %s, a %s, b %s", v.exposure().String(), v.score(a).String(), v.score(b).String())
	}
	// a leaves and keeps its share-time; it earns nothing after the exit.
	v.withdraw(a, math.I64(1_000))
	v.advance(4)
	if !v.exposure().Eq(fineSeconds(10_900)) || !v.score(a).Eq(fineSeconds(2_500)) ||
		!v.score(b).Eq(fineSeconds(8_400)) {
		t.Fatalf("L %s, a %s, b %s", v.exposure().String(), v.score(a).String(), v.score(b).String())
	}
	// A claim leaves the score and the time snapshot alone.
	timeSnapshot := b.time.Clone()
	v.claim(b)
	if !b.time.Eq(timeSnapshot) || !v.score(b).Eq(fineSeconds(8_400)) {
		t.Fatal("a claim changed the score")
	}
	if v.participants != 2 {
		t.Fatalf("participants: %d", v.participants)
	}
	eqUint(t, "reward before the award", v.reward(a), 0)

	v.award(math.I64(1_090))
	eqUint(t, "a reward", v.reward(a), 250)
	eqUint(t, "b reward", v.reward(b), 840)
	mustPanic(t, "time after the award", func() { v.advance(1) })
	mustPanic(t, "a second award", func() { v.award(math.I64(1)) })
	if !v.claim(a) || v.participants != 1 {
		t.Fatal("the claim did not realize a's reward")
	}
	eqUint(t, "a pending: sale gain and reward", a.pending, 500)
	if v.claim(a) || !a.pending.Eq(math.I64(500)) {
		t.Fatal("a second claim credited the reward again")
	}
	eqUint(t, "pot held", v.budgetRemaining(), 840)
	eqUint(t, "residual while b has not realized", v.residual(), 0)
	// After the award a withdrawal realizes the reward too.
	v.withdraw(b, math.I64(1_000))
	eqUint(t, "b pending: claimed sale gain and reward", b.pending, 750+840)
	if v.participants != 0 || !v.budgetRemaining().IsZero() || !v.residual().IsZero() {
		t.Fatalf("participants %d, remaining %s", v.participants, v.budgetRemaining().String())
	}
	if !v.score(b).Eq(fineSeconds(8_400)) {
		t.Fatal("the score changed after the award")
	}
}

func TestVaultSideRescalesLargeSale(t *testing.T) {
	v := newVaultSide()
	st := newSideStake()
	d := new(uint256.Uint).Lsh(uint256.One(), 62)
	v.deposit(st, d)
	v.sale(math.Sub(d, uint256.One()), math.I64(5))
	// 10^36 / 2^62 is below 10^27 twice over: two rescalings.
	if v.scale != 2 {
		t.Fatalf("scale: %d", v.scale)
	}
	eqDec(t, "P", v.product, "216840434497100886801490560173988342")
	checkP(t, v)
	eqUint(t, "D", v.total, 1)
	// d = 2^62 * F, so the deposit reads floor(2^62 * P / 10^18) fine units,
	// just below one share (F = 10^36).
	eqUint(t, "compounded", v.compounded(st), 0)
	eqUint(t, "gain", v.gain(st), 4)
}

// Share-time across scales (VAULT-SPEC D6.2): T is kept per scale, and a stake
// reads a later scale divided by 10^9 per scale, as G in 3.4. A view that reads
// further time without advancing gets what advancing gives.
func TestVaultSideShareTimeAcrossScales(t *testing.T) {
	v := newVaultSide()
	st := newSideStake()
	d := new(uint256.Uint).Lsh(uint256.One(), 62)
	v.deposit(st, d)
	v.advance(7)
	v.sale(math.Sub(d, uint256.One()), math.I64(5))
	if v.scale != 2 {
		t.Fatalf("scale: %d", v.scale)
	}
	v.advance(11)
	// T[0] = 7 * 10^36 and T[2] = 11 * P; the stake reads T[2] / 10^18.
	g := math.Add(math.Mul(math.I64(7), sidePrecision()), math.Div(math.Mul(math.I64(11), v.product), pow10x9(2)))
	if want := math.MulDiv(st.amount, g, sidePrecision()); !v.score(st).Eq(want) {
		t.Fatalf("score %s, want %s", v.score(st).String(), want.String())
	}
	// L: 2^62 owned shares for 7 s, then the one share left for 11 s.
	early := math.Mul(math.Mul(d, sideFine()), math.I64(7))
	if want := math.Add(early, fineSeconds(11)); !v.exposure().Eq(want) {
		t.Fatalf("L %s, want %s", v.exposure().String(), want.String())
	}
	// The stake holds just below the last share, so over the 11 s it earns
	// just below 11 share-seconds.
	late := math.Sub(v.score(st), early)
	if late.Gt(fineSeconds(11)) || math.Sub(fineSeconds(11), late).Gt(sideFine()) {
		t.Fatalf("share-time at scale 2: %s", late.String())
	}
	preview := v.scoreAfter(st, 13)
	v.advance(13)
	if !preview.Eq(v.score(st)) {
		t.Fatalf("preview %s, advanced %s", preview.String(), v.score(st).String())
	}
	// A preview at the snapshot scale reads the same as advancing too.
	fresh := newSideStake()
	v.deposit(fresh, math.I64(5))
	preview = v.scoreAfter(fresh, 17)
	v.advance(17)
	if !preview.Eq(v.score(fresh)) || !v.score(fresh).Eq(fineSeconds(85)) {
		t.Fatalf("preview %s, advanced %s", preview.String(), v.score(fresh).String())
	}
}

func TestVaultSideScaleSteps(t *testing.T) {
	v := newVaultSide()
	st := newSideStake()
	v.deposit(st, new(uint256.Uint).Lsh(uint256.One(), 62))
	rescaled := 0
	for v.total.Gt(math.I64(1)) {
		q := math.Div(v.total, math.I64(2))
		oldP, oldScale := v.product.Clone(), v.scale
		exact := math.MulDiv(oldP, math.Sub(v.total, q), v.total)
		v.sale(q, math.I64(1))
		checkP(t, v)
		if exact.Lt(sideMinP()) {
			if v.scale != oldScale+1 {
				t.Fatalf("expected one rescaling, scale %d -> %d", oldScale, v.scale)
			}
			rescaled++
		} else if v.scale != oldScale || !v.product.Eq(exact) {
			t.Fatalf("unexpected rescaling at scale %d", oldScale)
		}
	}
	// 62 halvings shrink P by about 2^62, crossing 10^9 twice.
	if rescaled != 2 || uint64(len(v.sums)) != v.scale+1 {
		t.Fatalf("rescaled %d times, %d sums", rescaled, len(v.sums))
	}
}

func TestVaultSideOldDepositsAndScaleGains(t *testing.T) {
	v := newVaultSide()
	st := newSideStake()
	v.deposit(st, dec("9000000000000000000"))
	st.product = sideMinP()
	v.collateral = dec("1000000000000000000000")

	// k = 3: 9 * 10^18 * 10^36 / 10^27 / 10^27 = 9.
	v.scale = 3
	eqUint(t, "three scales", v.compounded(st), 9)
	v.scale = 8
	eqUint(t, "eight scales", v.compounded(st), 0)
	// 10^81 would overflow; more than eight scales read zero.
	v.scale = 9
	eqUint(t, "nine scales", v.compounded(st), 0)

	// G = (S0 - S_t) + S1 / 10^9 + S2 / 10^18 + S3 / 10^27.
	st.amount = math.Mul(math.I64(1_000), sideFine())
	st.sum = dec("1000000000000000000000000000")
	v.sums = []*uint256.Uint{
		dec("3000000000000000000000000000"),
		dec("5000000000000000000000000000000000000"),
		dec("7000000000000000000000000000000000000000000000"),
		dec("900000000000000000000000000000000000000000000000000000000"),
	}
	v.scale = 3
	// G = 2e27 + 5e27 + 7e27 + 9e29 = 914e27; gain = 1000 * 914e27 / 1e27.
	eqUint(t, "gain over three later scales", v.gain(st), 914_000)
}

// orderRun runs a fixed sequence with two equal stakes. Mid-way it settles one
// of them, then both exit, the settled one first, and the side is awarded a
// pot. It returns the shares and the collateral, sale gains and reward, paid
// to each.
func orderRun(aFirst bool) (int64, int64, int64, int64) {
	v := newVaultSide()
	a, b, c := newSideStake(), newSideStake(), newSideStake()
	v.deposit(a, math.I64(1_000_003))
	v.deposit(b, math.I64(1_000_003))
	v.deposit(c, math.I64(777_777))
	v.advance(600)
	v.sale(math.I64(333_331), math.I64(123_457))
	v.sale(math.I64(500_009), math.I64(77_777))
	first, second := a, b
	if !aFirst {
		first, second = b, a
	}
	v.advance(1_200)
	v.settle(first)
	v.sale(math.I64(12_345), math.I64(999))
	v.advance(3_000)
	v.sale(math.I64(400_000), math.I64(314_159))
	v.advance(900)
	all := math.I64(1 << 62)
	f := v.withdraw(first, all)
	s := v.withdraw(second, all)
	v.advance(450)
	v.award(math.I64(31_337))
	v.claim(first)
	v.claim(second)
	if aFirst {
		return math.ToInt64(f), math.ToInt64(first.pending), math.ToInt64(s), math.ToInt64(second.pending)
	}
	return math.ToInt64(s), math.ToInt64(second.pending), math.ToInt64(f), math.ToInt64(first.pending)
}

// mustPanic fails unless fn panics. The side has no realm boundary, so a
// plain recover catches its aborts.
func mustPanic(t *testing.T, label string, fn func()) {
	t.Helper()
	defer func() {
		if recover() == nil {
			t.Fatalf("%s: expected abort", label)
		}
	}()
	fn()
}

func near(t *testing.T, label string, x, y, tol int64) {
	t.Helper()
	diff := x - y
	if diff < 0 {
		diff = -diff
	}
	if diff > tol {
		t.Fatalf("%s: %d and %d differ by more than %d", label, x, y, tol)
	}
}

func TestVaultSideOrderIndependence(t *testing.T) {
	const sales = 4
	aS1, aC1, bS1, bC1 := orderRun(true)
	aS2, aC2, bS2, bC2 := orderRun(false)
	if aS1 == 0 || aC1 == 0 {
		t.Fatal("sequence paid nothing")
	}
	near(t, "shares a vs b, a first", aS1, bS1, sales)
	near(t, "collateral a vs b, a first", aC1, bC1, sales)
	near(t, "shares a vs b, b first", aS2, bS2, sales)
	near(t, "collateral a vs b, b first", aC2, bC2, sales)
	near(t, "a shares across orders", aS1, aS2, sales)
	near(t, "a collateral across orders", aC1, aC2, sales)
	near(t, "b shares across orders", bS1, bS2, sales)
	near(t, "b collateral across orders", bC1, bC2, sales)
}

func TestVaultSideRandomSums(t *testing.T) {
	v := newVaultSide()
	stakes := []*sideStake{newSideStake(), newSideStake(), newSideStake(), newSideStake()}
	seed := int64(20261212)
	next := func(n int64) int64 {
		seed = (seed*1103515245 + 12345) % 2147483648
		return seed % n
	}
	received, paid := zero(), zero()
	modelD := zero()
	for i := 0; i < 200; i++ {
		st := stakes[next(int64(len(stakes)))]
		switch next(5) {
		case 0:
			amount := math.I64(1 + next(1_000_000)*next(1_000_000))
			v.deposit(st, amount)
			modelD = math.Add(modelD, amount)
		case 1:
			want := math.MulDiv(v.compounded(st), math.I64(next(15)), math.I64(10))
			out := v.withdraw(st, want)
			modelD = math.Sub(modelD, out)
		case 2, 3:
			avail := v.forSale()
			if avail.IsZero() {
				continue
			}
			q := avail
			if next(3) != 0 {
				q = math.Add(math.I64(1), math.Mod(math.I64(next(1<<31)), avail))
			}
			e := math.I64(next(10_000_000))
			v.sale(q, e)
			checkP(t, v)
			received = math.Add(received, e)
			modelD = math.Sub(modelD, q)
		case 4:
			if next(2) == 0 {
				v.advance(next(5_000))
			} else {
				v.claim(st)
				paid = math.Add(paid, st.pending)
				st.pending = zero()
			}
		}
		if !v.total.Eq(modelD) {
			t.Fatalf("op %d: D %s, model %s", i, v.total.String(), modelD.String())
		}
		shares, gains, pending, scores := zero(), zero(), zero(), zero()
		participants := 0
		for _, s := range stakes {
			shares = math.Add(shares, v.compounded(s))
			gains = math.Add(gains, uncappedGain(v, s))
			pending = math.Add(pending, s.pending)
			scores = math.Add(scores, v.score(s))
			if s.participates() {
				participants++
			}
		}
		if shares.Gt(v.total) {
			t.Fatalf("op %d: compounded %s > D %s", i, shares.String(), v.total.String())
		}
		if gains.Gt(v.collateral) {
			t.Fatalf("op %d: gains %s > collateral %s", i, gains.String(), v.collateral.String())
		}
		if !math.Add(math.Add(v.collateral, pending), paid).Eq(received) {
			t.Fatalf("op %d: collateral not conserved", i)
		}
		if scores.Gt(v.exposure()) || participants != v.participants {
			t.Fatalf("op %d: scores %s, L %s, %d participants counted %d", i, scores.String(),
				v.exposure().String(), participants, v.participants)
		}
	}
	if v.scale == 0 {
		t.Fatal("sequence never rescaled")
	}
	// Award a pot: every stake realizes floor(pot * score / L) once, and the
	// side keeps the rounding remainder until the last participant realizes.
	pot := math.I64(1_000_000_007)
	scores, rewards := zero(), zero()
	for _, s := range stakes {
		scores = math.Add(scores, v.score(s))
	}
	v.award(pot)
	for _, s := range stakes {
		if !v.residual().IsZero() {
			t.Fatal("the residual was released before every participant realized")
		}
		r := v.reward(s)
		want := math.Add(s.pending, math.Add(v.gain(s), r))
		v.claim(s)
		if !s.pending.Eq(want) || !v.reward(s).IsZero() {
			t.Fatal("the claim did not move the gain and the reward to pending once")
		}
		rewards = math.Add(rewards, r)
	}
	if v.participants != 0 || !v.residual().Eq(math.Sub(pot, rewards)) {
		t.Fatalf("participants %d, residual %s, rewards %s", v.participants, v.residual().String(), rewards.String())
	}
	// The remainder is the floor of each reward plus the share-time no stake
	// earned: at most len(stakes) + pot * (L - scores) / L, rounded up.
	gap := math.MulDivUp(pot, math.Sub(v.exposure(), scores), v.exposure())
	if v.residual().Gt(math.Add(gap, math.I64(int64(len(stakes))))) {
		t.Fatalf("residual %s, bound %s", v.residual().String(), gap.String())
	}
}

func TestVaultSideFloorAndReset(t *testing.T) {
	v := newVaultSide()
	eqUint(t, "empty side for sale", v.forSale(), 0)
	mustPanic(t, "sale from an empty side", func() { v.sale(math.I64(1), math.I64(1)) })

	// The floor never limits a withdrawal.
	solo := newSideStake()
	v.deposit(solo, math.I64(10))
	eqUint(t, "for sale with one deposit", v.forSale(), 9)
	eqUint(t, "full withdrawal", v.withdraw(solo, math.I64(10)), 10)
	eqUint(t, "D after full withdrawal", v.total, 0)

	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(10))
	v.deposit(b, math.I64(7))
	eqUint(t, "for sale", v.forSale(), 16)
	mustPanic(t, "sale of the last share", func() { v.sale(math.I64(17), math.I64(1)) })
	mustPanic(t, "sale of nothing", func() { v.sale(zero(), math.I64(1)) })
	// P = 10^36 * 9 / 17; a holds floor(90 / 17) = 5 and b floor(63 / 17) = 3.
	v.sale(math.I64(8), math.I64(1_000))
	eqUint(t, "a compounded", v.compounded(a), 5)
	eqUint(t, "b compounded", v.compounded(b), 3)
	eqUint(t, "a withdrawn", v.withdraw(a, math.I64(100)), 5)
	if v.deposits != 1 || v.product.Eq(sidePrecision()) {
		t.Fatal("side reset while a deposit remained")
	}
	v.deposit(b, math.I64(5))
	eqUint(t, "for sale after refill", v.forSale(), 8)
	v.advance(60)
	exposure, bScore := v.exposure(), v.score(b)
	eqUint(t, "last withdrawal", v.withdraw(b, math.I64(1_000)), 8)
	if v.deposits != 0 || b.pending.IsZero() {
		t.Fatalf("deposits %d after the last withdrawal", v.deposits)
	}
	if !v.product.Eq(sidePrecision()) || v.scale != 0 || len(v.sums) != 1 || !v.sums[0].IsZero() ||
		len(v.times) != 1 || !v.times[0].IsZero() {
		t.Fatal("empty side was not reset")
	}
	// The reset keeps L and the scores (VAULT-SPEC D6.2).
	if !v.exposure().Eq(exposure) || !v.score(b).Eq(bScore) || bScore.IsZero() {
		t.Fatal("the reset changed L or a score")
	}
	eqUint(t, "dust", v.total, 1)
	// Rounding dust stays in D, owned by nobody, and nothing is for sale.
	eqUint(t, "for sale on a side with only dust", v.forSale(), 0)
	dust := v.total.Clone()
	fresh := newSideStake()
	v.deposit(fresh, math.I64(50))
	eqUint(t, "fresh deposit", v.compounded(fresh), 50)
	if !v.total.Eq(math.Add(dust, math.I64(50))) {
		t.Fatal("dust lost on a new deposit")
	}
}

// A deposit three scales old still holds shares when D is near 2^62. It must
// earn its part of later share-time and of a later sale (VAULT-SPEC 3.4, D6.2,
// section 7 item 10).
func TestVaultSideOldDepositEarnsLaterScaleGains(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	d := new(uint256.Uint).Lsh(uint256.One(), 62)
	v.deposit(a, d)
	// Leave P just above 10^27 at scale 0, then take b's snapshot there.
	keep := math.Add(math.MulDivUp(d, uint256.One(), pow10x9(1)), uint256.One())
	v.sale(math.Sub(d, keep), zero())
	v.deposit(b, d)
	// Three sales that each just cross into the next scale.
	for i := 0; i < 3; i++ {
		rest := math.Sub(math.Div(math.Mul(sideMinP(), v.total), v.product), uint256.One())
		rest = math.Max(rest, uint256.One())
		v.sale(math.Sub(v.total, rest), zero())
	}
	if v.scale != 3 || b.scale != 0 {
		t.Fatalf("scale %d, snapshot scale %d", v.scale, b.scale)
	}
	eqUint(t, "D", v.total, 3)
	eqUint(t, "b compounded", v.compounded(b), 2)
	// b holds 2.999999997 of the 3 shares: over 1,000 s it earns about
	// 2,999.999997 share-seconds. Each floor of T read at a later scale costs
	// it less than d / P_t fine-unit seconds, below 10^-8 share-seconds.
	before := v.score(b)
	v.advance(1_000)
	earned := math.Sub(v.score(b), before)
	held := math.Mul(v.compoundedFine(b), math.I64(1_000))
	tolerance := math.Add(math.I64(1_000), math.Mul(math.I64(9), math.Div(b.amount, b.product)))
	if math.AbsDiff(earned, held).Gt(tolerance) {
		t.Fatalf("b earned %s fine-unit seconds holding %s", earned.String(), held.String())
	}
	if earned.Lt(math.Mul(math.I64(2_999), fineSeconds(1))) {
		t.Fatalf("b earned only %s", earned.String())
	}
	// It also earns 2,999,999.997 of a sale's 3,000,000.
	v.sale(math.I64(1), math.I64(3_000_000))
	eqUint(t, "b gain", v.gain(b), 2_999_999)
	if uncappedGain(v, b).Gt(v.collateral) {
		t.Fatal("the gain cap binds")
	}
}

// Empty time adds nothing to L: neither a side without shares nor a side that
// holds only ownerless dust. A later deposit earns only its own interval
// (VAULT-SPEC D6.1, D6.2).
func TestVaultSideEmptyTimeAddsNoExposure(t *testing.T) {
	v := newVaultSide()
	v.advance(500)
	eqUint(t, "L of an empty side", v.exposure(), 0)
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(10))
	v.deposit(b, math.I64(7))
	v.sale(math.I64(8), math.I64(100))
	v.withdraw(a, math.I64(100))
	v.withdraw(b, math.I64(100))
	eqUint(t, "dust", v.total, 1)
	exposure := v.exposure()
	v.advance(1_000)
	if !v.exposure().Eq(exposure) || !exposure.IsZero() {
		t.Fatalf("L %s: the dust or the deposits that left without time added share-time", v.exposure().String())
	}
	late := newSideStake()
	v.deposit(late, math.I64(4))
	v.advance(25)
	if !v.score(late).Eq(fineSeconds(100)) || !v.exposure().Eq(fineSeconds(100)) {
		t.Fatalf("late deposit %s, L %s", v.score(late).String(), v.exposure().String())
	}
	if !v.score(a).IsZero() || !v.score(b).IsZero() {
		t.Fatal("a deposit earned time it was not in the side")
	}
}

// Deposits are kept in fine units, so settling never cuts them to whole shares.
// A withdrawal of every whole share removes the deposit and leaves its fraction
// to the side as ownerless inventory (VAULT-SPEC 3.6).
func TestVaultSideSettlingKeepsFractions(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(1))
	v.deposit(b, math.I64(2))
	// Two of three shares sold: a holds 1/3 and b 2/3 of the last share.
	v.sale(math.I64(2), math.I64(300))
	v.settle(a)
	eqDec(t, "a settled", a.amount, "333333333333333333333333333333333333")
	eqUint(t, "a pending", a.pending, 100)
	if v.deposits != 2 {
		t.Fatalf("settling removed a fractional deposit: %d deposits", v.deposits)
	}
	// a keeps earning its third of the share-time.
	before := v.score(a)
	v.advance(30)
	eqDec(t, "a share-time after settling", math.Sub(v.score(a), before), "9999999999999999999999999999999999990")
	eqUint(t, "a withdrawn", v.withdraw(a, math.I64(5)), 0)
	eqDec(t, "U", v.unowned, "333333333333333333333333333333333333")
	if !a.amount.IsZero() || v.deposits != 1 {
		t.Fatal("the withdrawal of every whole share did not remove the deposit")
	}
}

// U is rounded down at every sale and becomes D * F when the side resets
// (VAULT-SPEC 3.7, 3.8, section 7 item 14).
func TestVaultSideOwnerlessInventory(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(10))
	v.deposit(b, math.I64(7))
	// P = 10^36 * 9 / 17: a holds 90/17 and b 63/17 shares.
	v.sale(math.I64(8), math.I64(1_000))
	eqUint(t, "a withdrawn", v.withdraw(a, math.I64(100)), 5)
	// a leaves 5/17 of a share behind, floored in fine units.
	eqDec(t, "U after a leaves", v.unowned, "294117647058823529411764705882352940")
	// U shrinks with the side: floor(U * 2 / 4).
	v.sale(math.I64(2), math.I64(100))
	eqDec(t, "U after a sale", v.unowned, "147058823529411764705882352941176470")
	if v.owned().Lt(v.compoundedFine(b)) {
		t.Fatal("owned is below the remaining deposit")
	}
	eqUint(t, "b withdrawn", v.withdraw(b, math.I64(100)), 1)
	eqUint(t, "dust", v.total, 1)
	eqDec(t, "U after the reset", v.unowned, "1000000000000000000000000000000000000")
	eqUint(t, "owned after the reset", v.owned(), 0)
}

// After a full withdrawal leaves a fraction of a share behind, L counts only
// the owned inventory, so the remaining deposit earns all of the side's later
// share-time up to rounding (VAULT-SPEC D6.1, section 7 item 14).
func TestVaultSideExposureSkipsOwnerlessInventory(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(2))
	v.deposit(b, math.I64(1))
	// One of three shares sold: a holds 4/3 and b 2/3 of the two left.
	v.sale(math.I64(1), math.I64(30))
	// a takes its one whole share and leaves 1/3 of a share to nobody.
	eqUint(t, "a withdrawn", v.withdraw(a, math.I64(5)), 1)
	eqUint(t, "D", v.total, 1)
	exposure, score := v.exposure(), v.score(b)
	v.advance(90)
	// Counting D would add 90 share-seconds, of which b holds only 60. L adds
	// the owned 2/3 share, two fine units above b's deposit after the floors
	// of P and of a's settlement (VAULT-SPEC 3.8).
	eqDec(t, "L added", math.Sub(v.exposure(), exposure), "60000000000000000000000000000000000120")
	eqDec(t, "b earned", math.Sub(v.score(b), score), "59999999999999999999999999999999999940")
}

// Ownerless inventory outweighs the deposit about 10^9 to 1, and thousands of
// sales and settles have run since the reset. The deposit still earns all of
// the side's later share-time except at most the gap of VAULT-SPEC 3.8,
// owned - V <= n + s * 10^-27 * D_max * F fine units with n settles and sales,
// s sales and D_max = 10^9 shares, times the seconds. Its part of a pot falls
// short of the whole by at most that gap's share of L plus one unit (section
// 7 item 18).
func TestVaultSideExposureWithLittleOwnedInventory(t *testing.T) {
	v := newVaultSide()
	a, b, c := newSideStake(), newSideStake(), newSideStake()
	v.deposit(a, math.I64(1))
	v.deposit(b, math.I64(999_999_999))
	// a keeps 10^-9 of the last share; b leaves the rest of it to nobody.
	v.sale(math.I64(999_999_999), math.I64(400_000_000))
	v.withdraw(b, math.I64(1))
	n, s := int64(4), int64(1)
	// c deposits, one share sells, and c leaves its fraction behind.
	for i := 0; i < 2_000; i++ {
		v.deposit(c, math.I64(1_000))
		v.sale(math.I64(1), math.I64(1))
		v.withdraw(c, math.I64(1_000))
		n += 3
		s++
	}
	if v.deposits != 1 {
		t.Fatalf("%d deposits remain", v.deposits)
	}
	ratio := math.Div(v.unowned, v.compoundedFine(a))
	if ratio.Lt(math.I64(1_000_000_000)) {
		t.Fatalf("ownerless inventory outweighs the deposit only %s to 1", ratio.String())
	}
	if !v.exposure().IsZero() || !v.score(a).IsZero() {
		t.Fatal("share-time without time")
	}
	const seconds = 1_000
	v.advance(seconds)
	gap := math.Sub(v.exposure(), v.score(a))
	// (n + s * 10^18) fine units per second, plus one for the floor.
	bound := math.Add(math.Mul(math.Add(math.I64(n), math.Mul(math.I64(s), math.I64(1_000_000_000_000_000_000))),
		math.I64(seconds)), math.I64(1))
	t.Logf("U/owned %s, n %d, s %d: L %s, the deposit's share-time falls short by %s, bound %s",
		ratio.String(), n, s, v.exposure().String(), gap.String(), bound.String())
	if gap.Gt(bound) {
		t.Fatalf("share-time gap %s above %s", gap.String(), bound.String())
	}
	pot := math.I64(1_000_000_000_000_000_000)
	v.award(pot)
	shortfall := math.Sub(pot, v.reward(a))
	if shortfall.Gt(math.Add(math.MulDivUp(pot, gap, v.exposure()), math.I64(1))) {
		t.Fatalf("the deposit's reward falls %s short of the pot", shortfall.String())
	}
}

// Deposits, sales, a reset when the last deposit leaves, and new deposits: L
// and the old scores survive the reset, the new deposits earn only their own
// time, and the pot is divided over all of them (VAULT-SPEC 3.7, D6.2).
func TestVaultSideScoresSurviveResetAndRefill(t *testing.T) {
	v := newVaultSide()
	a, b, c := newSideStake(), newSideStake(), newSideStake()
	v.deposit(a, math.I64(40))
	v.deposit(b, math.I64(60))
	v.advance(100)
	v.sale(math.I64(50), math.I64(5_000))
	v.advance(100)
	// Both hold half their deposit after the sale: 20 and 30 shares.
	if !v.score(a).Eq(fineSeconds(6_000)) || !v.score(b).Eq(fineSeconds(9_000)) {
		t.Fatalf("a %s, b %s", v.score(a).String(), v.score(b).String())
	}
	v.withdraw(a, math.I64(1_000))
	v.withdraw(b, math.I64(1_000))
	if v.deposits != 0 || v.scale != 0 || !v.product.Eq(sidePrecision()) {
		t.Fatal("the side did not reset")
	}
	v.advance(50)
	v.deposit(c, math.I64(10))
	v.deposit(a, math.I64(10))
	v.advance(30)
	if !v.score(a).Eq(fineSeconds(6_300)) || !v.score(b).Eq(fineSeconds(9_000)) ||
		!v.score(c).Eq(fineSeconds(300)) || !v.exposure().Eq(fineSeconds(15_600)) {
		t.Fatalf("a %s, b %s, c %s, L %s", v.score(a).String(), v.score(b).String(), v.score(c).String(),
			v.exposure().String())
	}
	if v.participants != 3 {
		t.Fatalf("participants: %d", v.participants)
	}
	v.award(math.I64(15_600))
	eqUint(t, "a reward", v.reward(a), 6_300)
	eqUint(t, "b reward", v.reward(b), 9_000)
	eqUint(t, "c reward", v.reward(c), 300)
}

// A participant whose part of the pot rounds to zero realizes it with a claim,
// which reports the realization, so the side can account for every
// participant and then hold only a proven remainder (VAULT-SPEC D6.5).
func TestVaultSideZeroRewardIsRealized(t *testing.T) {
	v := newVaultSide()
	small, large := newSideStake(), newSideStake()
	v.deposit(small, math.I64(1))
	v.deposit(large, math.I64(1_000_000_000_000))
	v.advance(10)
	v.withdraw(small, math.I64(1))
	v.award(math.I64(1_000))
	eqUint(t, "small reward", v.reward(small), 0)
	if v.participants != 2 || !small.pending.IsZero() {
		t.Fatalf("participants %d, pending %s", v.participants, small.pending.String())
	}
	if !v.claim(small) || v.participants != 1 || !small.pending.IsZero() {
		t.Fatal("the zero reward was not realized")
	}
	if v.claim(small) {
		t.Fatal("a second claim reported a realization")
	}
	eqUint(t, "residual while large has not realized", v.residual(), 0)
	v.claim(large)
	eqUint(t, "large reward", large.pending, 999)
	eqUint(t, "proven remainder", v.residual(), 1)
	// A stake that never took part has nothing to realize.
	if v.claim(newSideStake()) {
		t.Fatal("an empty stake reported a realization")
	}
}

// claimRun runs one sequence with optional claims between the steps and
// returns everything each stake was paid, sale gains and rewards.
func claimRun(claims bool) []int64 {
	v := newVaultSide()
	stakes := []*sideStake{newSideStake(), newSideStake(), newSideStake()}
	paid := []int64{0, 0, 0}
	claimAll := func(force bool) {
		if !claims && !force {
			return
		}
		for i, st := range stakes {
			v.claim(st)
			paid[i] += math.ToInt64(st.pending)
			st.pending = zero()
		}
	}
	v.deposit(stakes[0], math.I64(700_001))
	v.deposit(stakes[1], math.I64(300_007))
	v.advance(1_234)
	v.sale(math.I64(400_003), math.I64(222_221))
	claimAll(false)
	v.deposit(stakes[2], math.I64(123_457))
	v.advance(777)
	claimAll(false)
	v.sale(math.I64(500_000), math.I64(333_333))
	v.withdraw(stakes[1], math.I64(100_000))
	v.advance(4_321)
	claimAll(false)
	v.withdraw(stakes[0], math.I64(1<<62))
	v.advance(99)
	v.award(math.I64(987_654_321))
	claimAll(false)
	v.withdraw(stakes[1], math.I64(1<<62))
	v.withdraw(stakes[2], math.I64(1<<62))
	claimAll(true)
	return paid
}

// Claims change nothing but the collateral already earned: with and without
// claims between the steps every stake is paid exactly the same sale gains and
// reward (VAULT-SPEC 3.6, D6.2, D6.5).
func TestVaultSideClaimTimingKeepsRewards(t *testing.T) {
	with, without := claimRun(true), claimRun(false)
	for i := range with {
		if with[i] != without[i] || with[i] == 0 {
			t.Fatalf("stake %d paid %d with claims and %d without", i, with[i], without[i])
		}
	}
}

// A view reads a stake's share-time after time the side has not added yet. The
// stake's time snapshot is nonzero, the read equals what advancing gives at the
// snapshot scale and at a later scale, and reading again changes nothing.
func TestVaultSideScorePreviewWithASnapshot(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(1_000_000_000_000))
	v.advance(100)
	v.deposit(b, math.I64(3_000_000_000_000))
	if b.time.IsZero() {
		t.Fatal("the second deposit's time snapshot is zero")
	}
	first, again := v.scoreAfter(b, 40), v.scoreAfter(b, 40)
	if !first.Eq(again) || !v.score(b).IsZero() {
		t.Fatal("a preview changed the side")
	}
	v.advance(40)
	if !v.score(b).Eq(first) || !first.Eq(math.Mul(fineSeconds(3_000_000_000_000), math.I64(40))) {
		t.Fatalf("preview %s, advanced %s", first.String(), v.score(b).String())
	}
	// A sale crosses into scale 1; both snapshots stay at scale 0.
	v.sale(math.I64(4_000_000_000_000-400), math.I64(1))
	if v.scale != 1 {
		t.Fatalf("scale: %d", v.scale)
	}
	v.advance(10)
	for _, st := range []*sideStake{a, b} {
		preview := v.scoreAfter(st, 25)
		if !preview.Eq(v.scoreAfter(st, 25)) {
			t.Fatal("a repeated preview differs")
		}
		saved := st.score.Clone()
		v.advance(25)
		if !v.score(st).Eq(preview) || !st.score.Eq(saved) {
			t.Fatalf("preview %s, advanced %s", preview.String(), v.score(st).String())
		}
	}
	// A preview of a stake whose snapshot is at the current scale.
	c := newSideStake()
	v.deposit(c, math.I64(7))
	preview := v.scoreAfter(c, 9)
	v.advance(9)
	if !v.score(c).Eq(preview) || !preview.Eq(fineSeconds(63)) {
		t.Fatalf("preview %s, advanced %s", preview.String(), v.score(c).String())
	}
}

// A reward read before the freeze, with the seconds a freeze would still add
// to the side, equals the reward after advancing those seconds and awarding
// the same pot, for a stake that left and one that stays across a scale
// change. A realized reward reads zero (VAULT-SPEC D6.5, 6).
func TestVaultSideRewardPreviewMatchesTheAward(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(1_000_000_000_000))
	v.advance(100)
	v.deposit(b, math.I64(2_000_000_000_000))
	v.sale(math.I64(3_000_000_000_000-1_200), math.I64(77))
	v.advance(50)
	eqUint(t, "a withdrawn", v.withdraw(a, math.I64(1<<62)), 400)
	if v.scale != 1 || b.scale != 0 {
		t.Fatalf("scale %d, b's snapshot scale %d", v.scale, b.scale)
	}
	pot := math.I64(1_000_000_000_000_000)
	exposure := v.exposure()
	preview := sideAward{pot: pot, exposure: v.exposureAfter(60), dt: 60}
	aPreview, bPreview := v.rewardIn(a, preview), v.rewardIn(b, preview)
	if !v.exposure().Eq(exposure) || v.awarded || !v.reward(a).IsZero() {
		t.Fatal("a preview changed the side")
	}
	v.advance(60)
	v.award(pot)
	eqUint(t, "a's reward", v.reward(a), 999_999_999_120_000)
	eqUint(t, "b's reward", v.reward(b), 879_999)
	if !v.reward(a).Eq(aPreview) || !v.reward(b).Eq(bPreview) {
		t.Fatalf("previews %s and %s", aPreview.String(), bPreview.String())
	}
	before := a.pending.Clone()
	v.claim(a)
	if !math.Sub(a.pending, before).Eq(aPreview) || !v.reward(a).IsZero() ||
		!v.rewardIn(a, sideAward{pot: v.pot, exposure: v.ownedTime}).IsZero() {
		t.Fatal("a realized reward is read again")
	}
}
