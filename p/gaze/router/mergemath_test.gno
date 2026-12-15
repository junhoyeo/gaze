// Ported from test/CalcSwapAmountFuzz.t.sol.
//
// Gno has no native fuzzer, so each property test drives a deterministic
// pseudo random generator over many iterations. The properties and the input
// ranges match the Solidity suite, and every case must hold for all iterations
// instead of for random selections that the tool recomputes on every run.
package router

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
)

// rng is a 64 bit linear congruential generator with the constants used by
// PCG style generators.
type rng struct {
	state uint64
}

func newRng(seed uint64) *rng {
	r := &rng{state: seed}
	r.next()
	return r
}

func (r *rng) next() uint64 {
	r.state = r.state*6364136223846793005 + 1442695040888963407
	return r.state
}

// bound returns a value in the inclusive range [lo, hi].
func (r *rng) bound(lo, hi uint64) uint64 {
	if hi <= lo {
		return lo
	}
	return lo + r.next()%(hi-lo+1)
}

// u256 returns a value in the inclusive range [lo, hi] for 256 bit bounds.
func (r *rng) u256(lo, hi *uint256.Uint) *uint256.Uint {
	if hi.Lte(lo) {
		return lo.Clone()
	}
	span := math.Add(math.Sub(hi, lo), uint256.One())
	raw := uint256.NewUint(r.next())
	raw.Lsh(raw, 64)
	raw.Add(raw, uint256.NewUint(r.next()))
	raw.Lsh(raw, 64)
	raw.Add(raw, uint256.NewUint(r.next()))
	raw.Lsh(raw, 64)
	raw.Add(raw, uint256.NewUint(r.next()))
	offset := new(uint256.Uint).Mod(raw, span)
	return math.Add(lo, offset)
}

func u(s string) *uint256.Uint {
	return math.ParseDecimal(s)
}

func maxUint() *uint256.Uint {
	return new(uint256.Uint).SetAllOne()
}

// Property: the swap size never exceeds the shares supplied.
func TestSwapAmountNeverExceedsSharesIn(t *testing.T) {
	r := newRng(1)
	hi := u("340282366920938463463374607431768211455") // type(uint128).max
	for i := 0; i < 500; i++ {
		sharesIn := r.u256(uint256.Zero(), hi)
		rIn := r.u256(uint256.Zero(), hi)
		rOut := r.u256(uint256.Zero(), hi)
		feeBps := int64(r.bound(0, 9999))
		got := CalcSwapAmountForMerge(sharesIn, rIn, rOut, feeBps)
		if got.Gt(sharesIn) {
			t.Fatalf("iteration %d: swap %s exceeds shares %s", i, got.String(), sharesIn.String())
		}
	}
}

// Property: a zero input returns zero.
func TestZeroInputsReturnZero(t *testing.T) {
	r := newRng(2)
	hi := u("340282366920938463463374607431768211455")
	for i := 0; i < 200; i++ {
		a := r.u256(uint256.One(), hi)
		b := r.u256(uint256.One(), hi)
		feeBps := int64(r.bound(0, 9999))
		if got := CalcSwapAmountForMerge(uint256.Zero(), a, b, feeBps); !got.IsZero() {
			t.Fatalf("zero sharesIn returned %s", got.String())
		}
		if got := CalcSwapAmountForMerge(a, uint256.Zero(), b, feeBps); !got.IsZero() {
			t.Fatalf("zero rIn returned %s", got.String())
		}
		if got := CalcSwapAmountForMerge(a, b, uint256.Zero(), feeBps); !got.IsZero() {
			t.Fatalf("zero rOut returned %s", got.String())
		}
	}
}

// Property: a fee at or above 100 percent returns zero instead of reverting.
func TestInvalidFeeBpsReturnsZero(t *testing.T) {
	r := newRng(3)
	hi := u("340282366920938463463374607431768211455")
	for i := 0; i < 200; i++ {
		sharesIn := r.u256(uint256.One(), hi)
		rIn := r.u256(uint256.One(), hi)
		rOut := r.u256(uint256.One(), hi)
		feeBps := int64(r.bound(10000, 20000))
		if got := CalcSwapAmountForMerge(sharesIn, rIn, rOut, feeBps); !got.IsZero() {
			t.Fatalf("fee %d returned %s", feeBps, got.String())
		}
	}
}

// Property: the solver is deterministic.
func TestDeterministic(t *testing.T) {
	r := newRng(4)
	hi := u("340282366920938463463374607431768211455")
	for i := 0; i < 200; i++ {
		sharesIn := r.u256(uint256.Zero(), hi)
		rIn := r.u256(uint256.Zero(), hi)
		rOut := r.u256(uint256.Zero(), hi)
		feeBps := int64(r.bound(0, 9999))
		first := CalcSwapAmountForMerge(sharesIn, rIn, rOut, feeBps)
		second := CalcSwapAmountForMerge(sharesIn, rIn, rOut, feeBps)
		if !first.Eq(second) {
			t.Fatalf("nondeterministic result")
		}
	}
}

// Property: values near the 256 bit maximum degrade to a bounded result.
func TestExtremeValues(t *testing.T) {
	for shift := uint(0); shift < 8; shift++ {
		veryLarge := new(uint256.Uint).Rsh(maxUint(), shift)
		got := CalcSwapAmountForMerge(veryLarge, veryLarge, veryLarge, 30)
		if got.Gt(veryLarge) {
			t.Fatalf("shift %d: result %s exceeds input", shift, got.String())
		}
	}
}

// Property: extreme reserve imbalance stays bounded.
func TestExtremeReserveImbalances(t *testing.T) {
	r := newRng(5)
	small := u("1000000000000000000")
	largeMax := u("340282366920938463463374607431768211455")
	shares := u("1000000000000000000")
	for i := 0; i < 100; i++ {
		a := r.u256(small, largeMax)
		// rIn far larger than rOut.
		if got := CalcSwapAmountForMerge(shares, a, small, 30); got.Gt(shares) {
			t.Fatalf("imbalance case 1 exceeded shares")
		}
		// rOut far larger than rIn.
		if got := CalcSwapAmountForMerge(shares, small, a, 30); got.Gt(shares) {
			t.Fatalf("imbalance case 2 exceeded shares")
		}
	}
}

// Property: a positive swap always leaves shares behind for the merge.
func TestSharesInBoundary(t *testing.T) {
	r := newRng(6)
	lo := u("10000000000")
	hi := u("3402823669209384634633746074317682114")
	for i := 0; i < 300; i++ {
		rIn := r.u256(lo, hi)
		rOut := r.u256(lo, hi)
		sharesIn := r.u256(uint256.One(), hi)
		got := CalcSwapAmountForMerge(sharesIn, rIn, rOut, 30)
		if got.Gt(sharesIn) {
			t.Fatalf("result exceeds shares")
		}
		if !got.IsZero() && got.Gte(sharesIn) {
			t.Fatalf("positive swap consumed all shares: %s of %s", got.String(), sharesIn.String())
		}
	}
}

// Property: very high fees never produce an oversized swap.
func TestHighFees(t *testing.T) {
	r := newRng(7)
	lo := u("10000000000")
	hi := u("3402823669209384634633746074317682114")
	for i := 0; i < 200; i++ {
		sharesIn := r.u256(lo, hi)
		rIn := r.u256(lo, hi)
		rOut := r.u256(lo, hi)
		feeBps := int64(r.bound(9000, 9999))
		got := CalcSwapAmountForMerge(sharesIn, rIn, rOut, feeBps)
		if got.Gt(sharesIn) {
			t.Fatalf("high fee result exceeded shares")
		}
	}
}

// Guard 1: rIn * 10000 overflow returns zero.
func TestOverflowGuardRIn10k(t *testing.T) {
	threshold := math.Add(math.Div(maxUint(), math.I64(math.BPS)), uint256.One())
	got := CalcSwapAmountForMerge(u("1000000000000000000"), threshold, u("1000000000000000000"), 30)
	if !got.IsZero() {
		t.Fatalf("expected zero, got %s", got.String())
	}
	got = CalcSwapAmountForMerge(u("1000000000000000000"), maxUint(), u("1000000000000000000"), 30)
	if !got.IsZero() {
		t.Fatalf("expected zero at max, got %s", got.String())
	}
}

// Guard 2: feeMultiplier * (sharesIn - rOut) overflow returns zero.
func TestOverflowGuardFmDiff(t *testing.T) {
	sharesIn := math.Add(math.Div(maxUint(), math.I64(9970)), u("1000000000000000000"))
	got := CalcSwapAmountForMerge(sharesIn, u("10000000000"), uint256.One(), 30)
	if !got.IsZero() {
		t.Fatalf("expected zero, got %s", got.String())
	}
}

// Guard 4: b squared overflow stays within bounds.
func TestOverflowGuardBSquared(t *testing.T) {
	half128 := u("170141183460469231731687303715884105727")
	for i := 0; i < 100; i++ {
		got := CalcSwapAmountForMerge(u("100"), half128, math.I64(int64(i+1)), 30)
		if got.Gt(u("100")) {
			t.Fatalf("b squared guard exceeded shares")
		}
	}
}

// Guard 3: sharesIn * rIn * 10000 overflow returns zero.
func TestOverflowGuardSharesInRIn10k(t *testing.T) {
	rIn := u("1000000000000000000000000000000") // 1e30
	// sharesIn > max / (rIn * 10000)
	limit := math.Div(maxUint(), math.Mul(rIn, math.I64(math.BPS)))
	sharesIn := math.Add(limit, uint256.One())
	got := CalcSwapAmountForMerge(sharesIn, rIn, u("1000000000000000000"), 30)
	if !got.IsZero() {
		t.Fatalf("expected zero, got %s", got.String())
	}
}

// Property: dust sized inputs stay bounded.
func TestVerySmallValues(t *testing.T) {
	for amount := int64(1); amount <= 100; amount++ {
		a := math.I64(amount)
		got := CalcSwapAmountForMerge(a, a, a, 30)
		if got.Gt(a) {
			t.Fatalf("dust case %d exceeded input", amount)
		}
	}
}

// Property: balanced reserves produce a swap that leaves shares to merge.
func TestBalancedReserves(t *testing.T) {
	r := newRng(8)
	lo := u("1000000000000000000")
	hi := u("3402823669209384634633746074317682114")
	for i := 0; i < 200; i++ {
		reserve := r.u256(lo, hi)
		sharesIn := r.u256(lo, reserve)
		feeBps := int64(r.bound(1, 500))
		rOut := math.Div(math.Mul(reserve, math.I64(99)), math.I64(100))
		got := CalcSwapAmountForMerge(sharesIn, reserve, rOut, feeBps)
		if got.Gt(sharesIn) {
			t.Fatalf("balanced case exceeded shares")
		}
		if !got.IsZero() && got.Gte(sharesIn) && sharesIn.Gt(lo) {
			t.Fatalf("balanced case consumed all shares")
		}
	}
}

// Property: two to one hundred times imbalance keeps both directions bounded.
func TestUnbalancedReserves(t *testing.T) {
	r := newRng(9)
	for i := 0; i < 200; i++ {
		sharesIn := r.u256(u("10000000000"), u("1000000000000000000000000"))
		smaller := r.u256(u("10000000000"), u("1000000000000000000"))
		ratio := int64(r.bound(2, 100))
		larger := math.Mul(smaller, math.I64(ratio))
		if larger.Gt(u("3402823669209384634633746074317682114")) {
			continue
		}
		if got := CalcSwapAmountForMerge(sharesIn, larger, smaller, 30); got.Gt(sharesIn) {
			t.Fatalf("unbalanced case 1 exceeded shares")
		}
		if got := CalcSwapAmountForMerge(sharesIn, smaller, larger, 30); got.Gt(sharesIn) {
			t.Fatalf("unbalanced case 2 exceeded shares")
		}
	}
}

// Edge case: the solver may never consume every share because at least one
// share must remain for the merge leg.
func TestSwapAmountEqualsRemaining(t *testing.T) {
	sharesIn := u("1000000000000000000000")
	got := CalcSwapAmountForMerge(sharesIn, uint256.One(), u("34028236692093846346337460743176821"), 30)
	if got.Gt(sharesIn) {
		t.Fatalf("swap exceeded shares")
	}
}

// Edge case: Newton iteration converges for awkward inputs.
func TestNewtonMethodConvergence(t *testing.T) {
	sharesIn := u("18446744073709551615")
	rIn := u("18446744073709551615")
	rOut := u("18446744073709551614")
	got := CalcSwapAmountForMerge(sharesIn, rIn, rOut, 30)
	if got.Gt(sharesIn) {
		t.Fatalf("newton case exceeded shares")
	}
	if !got.IsZero() && got.Gte(sharesIn) {
		t.Fatalf("newton case consumed all shares")
	}
}

// Edge case: negative b branch, where sharesIn exceeds rOut.
func TestNegativeBScenario(t *testing.T) {
	r := newRng(10)
	for i := 0; i < 200; i++ {
		sharesIn := r.u256(u("1000000000000000000"), u("18446744073709551615"))
		rOut := r.u256(uint256.One(), math.Sub(sharesIn, uint256.One()))
		got := CalcSwapAmountForMerge(sharesIn, u("1000000000000000000"), rOut, 30)
		if got.Gt(sharesIn) {
			t.Fatalf("negative b case exceeded shares")
		}
	}
}

// Edge case: positive b branch, where rOut exceeds sharesIn.
func TestPositiveBScenario(t *testing.T) {
	r := newRng(11)
	for i := 0; i < 200; i++ {
		sharesIn := r.u256(u("10000000000"), u("18446744073709551614"))
		rOut := r.u256(math.Add(sharesIn, uint256.One()), u("18446744073709551615"))
		got := CalcSwapAmountForMerge(sharesIn, u("1000000000000000000"), rOut, 30)
		if got.Gt(sharesIn) {
			t.Fatalf("positive b case exceeded shares")
		}
	}
}

// Sanity: a balanced pool with a small order produces a sensible split.
func TestMergeSplitIsEconomicallySane(t *testing.T) {
	sharesIn := u("1000000000000000000")
	rIn := u("10000000000000000000")
	rOut := u("10000000000000000000")
	swapAmount, amountOut := OptimalSplit(sharesIn, rIn, rOut, 30)
	if swapAmount.IsZero() || amountOut.IsZero() {
		t.Fatal("expected a nonzero AMM leg")
	}
	if swapAmount.Gte(sharesIn) {
		t.Fatalf("swap leg consumed all shares")
	}
	merged := CollateralFromMerge(sharesIn, swapAmount, amountOut)
	total := math.Add(merged, amountOut)
	if total.Lt(u("900000000000000000")) {
		t.Fatalf("sale proceeds too low: %s", total.String())
	}
}

func TestMergeSolverDiscriminantOverflowReturnsZero(t *testing.T) {
	// Both terms fit independently, while their sum exceeds uint256.
	reserve := u("16000000000000000000000000000000000")
	if got := CalcSwapAmountForMerge(reserve, reserve, reserve, 0); !got.IsZero() {
		t.Fatalf("overflowing discriminant returned %s", got.String())
	}
}

func TestMergeSolverCoefficientOverflowReturnsZero(t *testing.T) {
	reserve := math.Div(maxUint(), math.I64(math.BPS))
	if got := CalcSwapAmountForMerge(uint256.One(), reserve, reserve, 0); !got.IsZero() {
		t.Fatalf("overflowing coefficient returned %s", got.String())
	}
	if got := CalcSwapAmountForMerge(u("1000"), u("1000"), u("1000"), -1); !got.IsZero() {
		t.Fatal("negative fee should not produce a quote")
	}
}
