// Ported from test/PMFeeHook.t.sol and test/PMFeeHookReentrancy.t.sol.
package feehook

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
)

func bal(a, b int64) (*uint256.Uint, *uint256.Uint) {
	return math.I64(a), math.I64(b)
}

func TestDefaultConfigMatchesSource(t *testing.T) {
	c := DefaultConfig()
	if c.MinFeeBps != 10 || c.MaxFeeBps != 75 || c.MaxSkewFeeBps != 80 || c.FeeCapBps != 300 {
		t.Fatalf("default fees: %+v", c)
	}
	if c.CloseWindow != 3600 || c.BootstrapWindow != 172800 {
		t.Fatalf("default windows: %+v", c)
	}
	if c.CloseWindowMode() != CloseModeFixed {
		t.Fatalf("close window mode: %d", c.CloseWindowMode())
	}
	if !c.Enabled(FlagSkew) || !c.Enabled(FlagBootstrap) || !c.Enabled(FlagAsymmetric) ||
		!c.Enabled(FlagPriceImpact) || c.Enabled(FlagVolatility) {
		t.Fatal("default flags do not match the source configuration")
	}
}

func TestBootstrapDecayCurves(t *testing.T) {
	for mode := int64(0); mode < 4; mode++ {
		c := DefaultConfig()
		c.ExtraFlags = mode << 2
		start := int64(0)
		atStart := BootstrapFee(start, 0, c)
		half := BootstrapFee(start, c.BootstrapWindow/2, c)
		end := BootstrapFee(start, c.BootstrapWindow+1, c)
		if atStart != c.MaxFeeBps {
			t.Fatalf("mode %d start fee %d", mode, atStart)
		}
		if end != c.MinFeeBps {
			t.Fatalf("mode %d end fee %d", mode, end)
		}
		if half > atStart || half < end {
			t.Fatalf("mode %d midpoint %d outside range", mode, half)
		}
	}
	// Linear decay must be exactly halfway at half of the window.
	c := DefaultConfig()
	c.ExtraFlags = 0
	rangeBps := c.MaxFeeBps - c.MinFeeBps
	half := BootstrapFee(0, c.BootstrapWindow/2, c)
	if half < c.MinFeeBps+rangeBps/2-1 || half > c.MinFeeBps+rangeBps/2+1 {
		t.Fatalf("linear midpoint: %d", half)
	}
}

func TestSkewCurves(t *testing.T) {
	// A pool at 90/10 gives a probability of 1000 bps for YES, a skew of 4000.
	yes, no := bal(1_000, 9_000)
	for exp := int64(0); exp < 4; exp++ {
		c := DefaultConfig()
		c.ExtraFlags = exp
		fee := SkewFee(true, c, yes, no)
		if fee == 0 {
			t.Fatalf("exponent %d produced no skew fee", exp)
		}
		if fee > c.MaxSkewFeeBps {
			t.Fatalf("exponent %d exceeded the maximum: %d", exp, fee)
		}
	}
	// At or beyond the reference skew the maximum applies.
	c := DefaultConfig()
	c.ExtraFlags = 0
	max := SkewFee(true, c, math.I64(1), math.I64(9_999))
	if max != c.MaxSkewFeeBps {
		t.Fatalf("max skew fee: %d", max)
	}
	// A balanced pool pays nothing.
	if SkewFee(true, c, math.I64(1_000), math.I64(1_000)) != 0 {
		t.Fatal("balanced pool paid a skew fee")
	}
}

func TestAsymmetricFeeGrowsWithImbalance(t *testing.T) {
	c := DefaultConfig()
	balanced := AsymmetricFee(true, c, math.I64(1_000), math.I64(1_000))
	if balanced != 0 {
		t.Fatalf("balanced asymmetric fee: %d", balanced)
	}
	skewed := AsymmetricFee(true, c, math.I64(1_000), math.I64(9_000))
	if skewed <= 0 || skewed > c.AsymmetricFeeBps {
		t.Fatalf("skewed asymmetric fee: %d", skewed)
	}
}

func TestCloseWindowModes(t *testing.T) {
	now := int64(10_000)
	closeAt := now + 100
	state := MarketState{Close: closeAt}

	// Mode 0 halts.
	c := DefaultConfig()
	c.Flags = CloseModeHalt << 2
	if EnforceOpen(c, state, now) != Halted {
		t.Fatal("mode 0 should halt inside the close window")
	}

	// Mode 1 charges the fixed close fee.
	c = DefaultConfig()
	c.Flags = CloseModeFixed << 2
	fee := ComputeFee(c, Meta{Active: true, Start: 0, YesIsToken0: true}, state,
		math.I64(1_000), math.I64(1_000), nil, now)
	if fee != c.CloseWindowFeeBps {
		t.Fatalf("mode 1 fee: %d", fee)
	}

	// Mode 2 charges the minimum fee.
	c = DefaultConfig()
	c.Flags = CloseModeMinFee << 2
	fee = ComputeFee(c, Meta{Active: true, Start: 0, YesIsToken0: true}, state,
		math.I64(1_000), math.I64(1_000), nil, now)
	if fee != c.MinFeeBps {
		t.Fatalf("mode 2 fee: %d", fee)
	}

	// Mode 3 keeps the dynamic fee.
	c = DefaultConfig()
	c.Flags = CloseModeDynamic << 2
	fee = ComputeFee(c, Meta{Active: true, Start: 0, YesIsToken0: true}, state,
		math.I64(1_000), math.I64(1_000), nil, now)
	if fee != c.MinFeeBps {
		t.Fatalf("mode 3 fee: %d", fee)
	}

	// Outside the window the dynamic fee applies again.
	fee = ComputeFee(DefaultConfig(), Meta{Active: true, Start: now - 1_000_000, YesIsToken0: true},
		MarketState{Close: now + 100_000}, math.I64(1_000), math.I64(1_000), nil, now)
	if fee != DefaultConfig().MinFeeBps {
		t.Fatalf("outside window fee: %d", fee)
	}
}

func TestHaltedAfterCloseAndResolve(t *testing.T) {
	c := DefaultConfig()
	if EnforceOpen(c, MarketState{Close: 100}, 100) != Halted {
		t.Fatal("swap at the close time must halt")
	}
	if EnforceOpen(c, MarketState{Close: 1_000, Resolved: true}, 10) != Halted {
		t.Fatal("resolved market must halt")
	}
	if EnforceOpen(c, MarketState{Close: 1_000}, 10) != 0 {
		t.Fatal("open market should not halt")
	}
}

func TestFeeCapBinds(t *testing.T) {
	c := DefaultConfig()
	c.Flags = FlagSkew | FlagAsymmetric
	c.MaxSkewFeeBps = 10_000
	c.AsymmetricFeeBps = 10_000
	c.FeeCapBps = 250
	fee := ComputeFee(c, Meta{Active: true, Start: 0, YesIsToken0: true}, MarketState{Close: 1_000_000},
		math.I64(100), math.I64(9_900), nil, 0)
	if fee != c.FeeCapBps {
		t.Fatalf("cap: %d", fee)
	}
}

func TestUnregisteredPoolHalts(t *testing.T) {
	c := DefaultConfig()
	if ComputeFee(c, Meta{Active: false}, MarketState{}, math.I64(1), math.I64(1), nil, 0) != Halted {
		t.Fatal("unregistered pool must halt")
	}
}

func TestVolatilityFee(t *testing.T) {
	c := DefaultConfig()
	c.Flags = FlagVolatility
	c.VolatilityFeeBps = 50
	h := &History{}
	if VolatilityFee(h, 100, c) != 0 {
		t.Fatal("empty history paid a volatility fee")
	}
	h.Record(100, 1, 5000)
	h.Record(101, 2, 9000)
	if VolatilityFee(h, 101, c) != 0 {
		t.Fatal("two samples are below the minimum count")
	}
	h.Record(102, 3, 5000)
	h.Record(103, 4, 9000)
	fee := VolatilityFee(h, 103, c)
	if fee <= 0 || fee > c.VolatilityFeeBps {
		t.Fatalf("volatility fee: %d", fee)
	}
	// One snapshot per block only.
	before := h.Index
	h.Record(200, 4, 1000)
	if h.Index != before {
		t.Fatal("a second snapshot in the same block was recorded")
	}
}

func TestProbabilityAndImpact(t *testing.T) {
	if ProbabilityBps(math.I64(1_000), math.I64(1_000)) != 5000 {
		t.Fatal("balanced probability is not 5000")
	}
	if ProbabilityBps(uint256.Zero(), uint256.Zero()) != 5000 {
		t.Fatal("empty probability is not 5000")
	}
	if ProbabilityBps(math.I64(1), math.I64(3)) != 7500 {
		t.Fatal("probability is not the NO share of the pool")
	}
	impact := PriceImpactBps(true, math.I64(1_000), math.I64(1_000), math.I64(1_100), math.I64(910))
	if impact <= 0 {
		t.Fatalf("impact: %d", impact)
	}
	if PriceImpactBps(true, math.I64(1), math.I64(1), uint256.Zero(), math.I64(1)) != 0 {
		t.Fatal("empty reserve should report zero impact")
	}
}

func TestAmountOutQuote(t *testing.T) {
	out := AmountOutExactIn(math.I64(10_000), math.I64(1_000_000), math.I64(1_000_000), 30)
	if out.IsZero() {
		t.Fatal("quote is zero")
	}
	if AmountOutExactIn(uint256.Zero(), math.I64(1), math.I64(1), 30).IsZero() == false {
		t.Fatal("zero input must quote zero")
	}
	if !AmountOutExactIn(math.I64(1), math.I64(1), math.I64(1), 10_000).IsZero() {
		t.Fatal("a full fee must quote zero")
	}
}

func TestZeroReferenceSkewIsCapped(t *testing.T) {
	c := DefaultConfig()
	c.SkewRefBps = 0
	if SkewFee(true, c, math.I64(1_000), math.I64(1_100)) != c.MaxSkewFeeBps {
		t.Fatal("zero reference should return the maximum skew fee")
	}
}

func TestSkewCurvesKeepWideIntermediates(t *testing.T) {
	c := DefaultConfig()
	c.MaxSkewFeeBps = 10_000
	c.SkewRefBps = 5_000
	// The exact reference values use a basis-point ratio of 9998. The quartic
	// numerator is larger than int64, while every resulting fee fits in bps.
	want := []int64{9998, 9996, 9994, 9992}
	for exponent := int64(0); exponent < 4; exponent++ {
		c.ExtraFlags = exponent
		got := SkewFee(true, c, math.I64(1), math.I64(9_999))
		if got != want[exponent] {
			t.Fatalf("exponent %d fee %d, want %d", exponent, got, want[exponent])
		}
	}
}
