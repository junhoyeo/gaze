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

	// S += 7.5 * 10^35 * 30 / 300 = 7.5 * 10^34; gains 257.5 and 772.5 floor.
	v.gainOnly(math.I64(30))
	eqUint(t, "a gain after budget", v.gain(a), 257)
	eqUint(t, "b gain after budget", v.gain(b), 772)
	eqUint(t, "collateral", v.collateral, 1030)

	out := v.withdraw(a, math.I64(1_000))
	eqUint(t, "a withdrawn", out, 75)
	eqUint(t, "a pending", a.pending, 257)
	eqUint(t, "collateral after a", v.collateral, 773)
	eqUint(t, "D after a", v.total, 225)
	if v.deposits != 1 {
		t.Fatalf("deposits: %d", v.deposits)
	}

	// b alone: 3 of 225 sold for 7. S += 7.5e35 * 7 / 225 (floor).
	v.sale(math.I64(3), math.I64(7))
	eqUint(t, "b compounded after second sale", v.compounded(b), 222)
	eqUint(t, "b gain after second sale", v.gain(b), 779)
	v.settle(b)
	eqUint(t, "b pending", b.pending, 779)
	eqUint(t, "b settled deposit", math.Div(b.amount, sideFine()), 222)
	eqUint(t, "dust collateral", v.collateral, 1)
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
// of them, then both exit, the settled one first. It returns the shares and
// collateral paid to each.
func orderRun(aFirst bool) (int64, int64, int64, int64) {
	v := newVaultSide()
	a, b, c := newSideStake(), newSideStake(), newSideStake()
	v.deposit(a, math.I64(1_000_003))
	v.deposit(b, math.I64(1_000_003))
	v.deposit(c, math.I64(777_777))
	v.sale(math.I64(333_331), math.I64(123_457))
	v.sale(math.I64(500_009), math.I64(77_777))
	first, second := a, b
	if !aFirst {
		first, second = b, a
	}
	v.settle(first)
	v.sale(math.I64(12_345), math.I64(999))
	v.gainOnly(math.I64(31_337))
	v.sale(math.I64(400_000), math.I64(314_159))
	all := math.I64(1 << 62)
	f := v.withdraw(first, all)
	s := v.withdraw(second, all)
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
			if next(2) == 0 && v.takesGains() {
				e := math.I64(next(1_000_000))
				v.gainOnly(e)
				received = math.Add(received, e)
			} else {
				v.claim(st)
				paid = math.Add(paid, st.pending)
				st.pending = zero()
			}
		}
		if !v.total.Eq(modelD) {
			t.Fatalf("op %d: D %s, model %s", i, v.total.String(), modelD.String())
		}
		shares, gains, pending := zero(), zero(), zero()
		for _, s := range stakes {
			shares = math.Add(shares, v.compounded(s))
			gains = math.Add(gains, uncappedGain(v, s))
			pending = math.Add(pending, s.pending)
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
	}
	if v.scale == 0 {
		t.Fatal("sequence never rescaled")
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
	eqUint(t, "last withdrawal", v.withdraw(b, math.I64(1_000)), 8)
	if v.deposits != 0 || b.pending.IsZero() {
		t.Fatalf("deposits %d after the last withdrawal", v.deposits)
	}
	if !v.product.Eq(sidePrecision()) || v.scale != 0 || len(v.sums) != 1 || !v.sums[0].IsZero() {
		t.Fatal("empty side was not reset")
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
// earn its part of a later gain-only event (VAULT-SPEC 3.4, section 7 item 10).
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
	// b holds 2.999999997 of the 3 shares, so it earns 2,999,999.997 of 3,000,000.
	v.gainOnly(math.I64(3_000_000))
	eqUint(t, "b gain", v.gain(b), 2_999_999)
	if uncappedGain(v, b).Gt(v.collateral) {
		t.Fatal("the gain cap binds")
	}
}

// A side that holds only unowned dust takes no gains (VAULT-SPEC 3.3, section
// 7 item 12).
func TestVaultSideGainOnlyNeedsADeposit(t *testing.T) {
	v := newVaultSide()
	mustPanic(t, "gain on an empty side", func() { v.gainOnly(math.I64(10)) })
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(10))
	v.deposit(b, math.I64(7))
	v.sale(math.I64(8), math.I64(100))
	v.withdraw(a, math.I64(100))
	v.withdraw(b, math.I64(100))
	eqUint(t, "dust", v.total, 1)
	mustPanic(t, "gain on a side with only dust", func() { v.gainOnly(math.I64(10)) })
}

// A deposit that owns less than 10^-18 share keeps its side out of gain-only
// events (VAULT-SPEC 3.3, section 7 item 18).
func TestVaultSideGainOnlyNeedsTheParticipationFloor(t *testing.T) {
	v := newVaultSide()
	a, b, c := newSideStake(), newSideStake(), newSideStake()
	v.deposit(a, math.I64(1))
	v.deposit(b, math.I64(9_999_999_999))
	v.sale(math.I64(9_999_999_999), math.I64(1))
	v.withdraw(b, math.I64(1))
	// a holds 10^-10 share, and after a second round 10^-20 share.
	v.deposit(c, math.I64(9_999_999_999))
	v.sale(math.I64(9_999_999_999), math.I64(1))
	v.withdraw(c, math.I64(1))
	if v.deposits != 1 || !v.owned().Lt(sideMinOwned()) || v.compoundedFine(a).IsZero() {
		t.Fatalf("owned %s, deposit %s", v.owned().String(), v.compoundedFine(a).String())
	}
	if v.takesGains() {
		t.Fatal("a side below the floor takes gains")
	}
	mustPanic(t, "gain on a side below the floor", func() { v.gainOnly(math.I64(10)) })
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
	// a keeps earning its third of later gains.
	v.gainOnly(math.I64(30))
	eqUint(t, "a gain after settling", v.gain(a), 9)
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

// After a full withdrawal leaves a fraction of a share behind, a gain-only
// event pays the remaining deposits all of E up to rounding (VAULT-SPEC 3.3,
// section 7 item 14).
func TestVaultSideGainSkipsOwnerlessInventory(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(2))
	v.deposit(b, math.I64(1))
	// One of three shares sold: a holds 4/3 and b 2/3 of the two left.
	v.sale(math.I64(1), math.I64(30))
	// a takes its one whole share and leaves 1/3 of a share to nobody.
	eqUint(t, "a withdrawn", v.withdraw(a, math.I64(5)), 1)
	eqUint(t, "D", v.total, 1)
	before := v.gain(b)
	v.gainOnly(math.I64(9_000))
	// Dividing by D would pay b only 2/3 of the gain.
	near(t, "b's part of the gain", math.ToInt64(math.Sub(v.gain(b), before)), 9_000, 1)
	if uncappedGain(v, b).Gt(v.collateral) {
		t.Fatal("the gain cap binds")
	}
}

// Ownerless inventory outweighs the deposit about 10^9 to 1, and thousands of
// sales and settles have run since the reset. A gain-only event still pays the
// deposit all of E except at most the bound of VAULT-SPEC 3.8:
// E * (n * 10^-18 + s * 10^-27) with n settles and sales and s sales, plus one
// unit for the floor of the gain (section 7 item 18).
func TestVaultSideGainWithLittleOwnedInventory(t *testing.T) {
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
	e := int64(1_000_000_000_000_000_000)
	before := v.gain(a)
	v.gainOnly(math.I64(e))
	got := math.ToInt64(math.Sub(v.gain(a), before))
	// E * (n * 10^9 + s) / 10^27, rounded up.
	bound := math.ToInt64(math.Div(math.Mul(math.I64(e), math.I64(n*1_000_000_000+s)), sidePrecision().Div(sidePrecision(), sideScaleFactor()))) + 2
	t.Logf("U/owned %s, n %d, s %d: the deposit receives %d of %d, bound %d", ratio.String(), n, s, got, e, bound)
	if got > e || e-got > bound {
		t.Fatalf("the deposit received %d of %d, shortfall above %d", got, e, bound)
	}
	if uncappedGain(v, a).Gt(v.collateral) {
		t.Fatal("the gain cap binds")
	}
}
