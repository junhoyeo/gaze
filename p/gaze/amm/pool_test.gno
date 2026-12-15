package amm

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
)

func mustEq(t *testing.T, label string, got *uint256.Uint, want string) {
	t.Helper()
	if got.String() != want {
		t.Fatalf("%s: got %s, want %s", label, got.String(), want)
	}
}

func TestInitialLiquidity(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	a0 := math.I64(1_000_000)
	a1 := math.I64(1_000_000)
	used0, used1, liquidity := p.AddLiquidity(a0, a1, uint256.Zero(), uint256.Zero(), 1000, 1)
	mustEq(t, "used0", used0, "1000000")
	mustEq(t, "used1", used1, "1000000")
	mustEq(t, "liquidity", liquidity, "999000")
	mustEq(t, "supply", p.Supply, "1000000")
	if p.SpotPriceBps() != 5000 {
		t.Fatalf("spot probability: got %d, want 5000", p.SpotPriceBps())
	}
}

func TestSwapExactInPreservesK(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 1000, 1)
	out := p.SwapExactIn(math.I64(10_000), uint256.Zero(), true, 30, 1010, 3)
	if out.IsZero() {
		t.Fatal("swap produced zero output")
	}
	kBefore := math.Mul(math.I64(1_000_000), math.I64(1_000_000))
	kAfter := math.Mul(p.Reserve0, p.Reserve1)
	if kAfter.Lt(kBefore) {
		t.Fatalf("k decreased: %s < %s", kAfter.String(), kBefore.String())
	}
	// 10_000 in at 30 bps into a balanced pool yields roughly 9_872 out.
	if out.Lt(math.I64(9_700)) || out.Gt(math.I64(9_900)) {
		t.Fatalf("unexpected output %s", out.String())
	}
}

func TestSwapExactOutInverse(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 1000, 1)
	wantOut := math.I64(9_000)
	amountIn := p.AmountIn(wantOut, true, 30)
	if amountIn.IsZero() {
		t.Fatal("amountIn is zero")
	}
	q := NewPool("id0", "id1", "30")
	q.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 1000, 1)
	gotOut := q.SwapExactIn(amountIn, uint256.Zero(), true, 30, 1010, 3)
	if gotOut.Lt(wantOut) {
		t.Fatalf("exact out rounding: got %s, want at least %s", gotOut.String(), wantOut.String())
	}
}

func TestRemoveLiquidity(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	_, _, liquidity := p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 1000, 1)
	a0, a1 := p.RemoveLiquidity(liquidity, uint256.Zero(), uint256.Zero(), 1010, 3)
	if a0.Lt(math.I64(999_000)) || a1.Lt(math.I64(999_000)) {
		t.Fatalf("unexpected removal amounts %s %s", a0.String(), a1.String())
	}
	if p.Supply.String() != "1000" {
		t.Fatalf("remaining supply: got %s, want 1000", p.Supply.String())
	}
}

func TestTwapAccumulator(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	p.AddLiquidity(math.I64(1_000_000), math.I64(2_000_000), uint256.Zero(), uint256.Zero(), 1000, 1)
	checkpoint := p.YesCumulative.Clone()
	stamp := int64(1000)
	p.Update(p.Reserve0, p.Reserve1, stamp+3600, 721)
	// A pool without a market treats token0 as YES. Its probability is the
	// token1 reserve share, 2/3 with 10^18 precision, for 3600 seconds.
	mustEq(t, "accumulator", p.YesCumulative, "2399999999999999997600")
	if twap := TwapBetween(checkpoint, p.CumulativeAt(stamp+3600), stamp, stamp+3600); twap != 6666 {
		t.Fatalf("twap: got %d, want 6666", twap)
	}
}

// The accumulator adds the YES probability, so the average over a period is the
// average probability: equal time at 2/3 and 1/2 gives 7/12. The YES token of a
// market pool may be token1, and the accumulator follows it. Times are full
// seconds, so they pass 2^32 without wrapping, and observing an idle pool writes
// nothing.
func TestIdleTwapPast2To32Seconds(t *testing.T) {
	for _, yesIs0 := range []bool{true, false} {
		p := NewPool("id0", "id1", "30")
		p.Hook.Active = true
		p.Hook.YesIsToken0 = yesIs0
		start := int64(4294967296 - 120)
		p.Update(math.I64(10_000), math.I64(20_000), start, 1)
		c := p.CumulativeAt(start + 60)
		if !p.YesCumulative.IsZero() || p.BlockTimestampLast != start {
			t.Fatal("observing an idle pool changed the stored accumulator")
		}
		want1, want2 := int64(6666), int64(5833)
		if !yesIs0 {
			want1, want2 = 3333, 4166
		}
		if got := TwapBetween(c, p.CumulativeAt(start+120), start+60, start+120); got != want1 {
			t.Fatalf("YES is token0 %v: idle TWAP %d, want %d", yesIs0, got, want1)
		}
		p.Update(math.I64(10_000), math.I64(10_000), start+120, 25)
		if p.BlockTimestampLast != start+120 {
			t.Fatalf("last update %d, want %d", p.BlockTimestampLast, start+120)
		}
		if got := TwapBetween(c, p.CumulativeAt(start+180), start+60, start+180); got != want2 {
			t.Fatalf("YES is token0 %v: TWAP %d, want %d", yesIs0, got, want2)
		}
	}
}

// The review's zz_h_wrapclose_test, converted to assert the fix. The pool kept
// its last update time modulo 2^32 and compared it with the close, which it did
// not reduce, so past 2^32 seconds every update after the close recomputed the
// value at the close from a wrapped elapsed time. With a close at 2^32 + 100 the
// first update after it kept 2,147,483,723 x 10^18 where 75 x 10^18 is right,
// and the next update changed it again. The pool now keeps full seconds, so
// both updates keep the right value: even odds for the 150 seconds from the
// first update to the close.
func TestValueAtTheClosePast2To32Seconds(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	p.Hook.Active = true
	p.Hook.YesIsToken0 = true
	wrap := int64(4294967296)
	p.Hook.State.Close = wrap + 100
	p.Update(math.I64(10_000), math.I64(10_000), wrap-50, 1)
	p.Update(math.I64(10_000), math.I64(10_000), wrap+200, 51)
	first := p.CumulativeAtClose()
	p.Update(math.I64(10_000), math.I64(30_000), wrap+300, 71)
	second := p.CumulativeAtClose()
	want := math.Mul(math.I64(ProbabilityScale/2), math.I64(150))
	if !first.Eq(want) || !second.Eq(want) {
		t.Fatalf("value at the close %s after the first update past it and %s after the second, want %s",
			first.String(), second.String(), want.String())
	}
}

func TestHookFeeBootstrapDecays(t *testing.T) {
	p := NewPool("id0", "id1", "hook")
	p.Hook.Active = true
	p.Hook.YesIsToken0 = true
	p.Hook.Start = 0
	cfg := feehookDefaultForTest()
	p.Hook.Config = cfg
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 0, 1)

	atStart := p.CurrentFeeBps(0)
	mid := p.CurrentFeeBps(cfg.BootstrapWindow / 2)
	end := p.CurrentFeeBps(cfg.BootstrapWindow + 1)
	if atStart <= mid || mid <= end {
		t.Fatalf("bootstrap fee did not decay: start %d mid %d end %d", atStart, mid, end)
	}
	if end > cfg.FeeCapBps {
		t.Fatalf("fee above cap: %d", end)
	}
}

func TestHookHaltsAfterClose(t *testing.T) {
	p := NewPool("id0", "id1", "hook")
	p.Hook.Active = true
	p.Hook.Config = feehookDefaultForTest()
	p.Hook.State = feehookMarketStateForTest(5000, false)
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 0, 1)
	if fee := p.CurrentFeeBps(5000); fee != 10001 {
		t.Fatalf("expected halt, got %d", fee)
	}
}

func feehookDefaultForTest() feehook.Config {
	return feehook.DefaultConfig()
}

func feehookMarketStateForTest(close int64, resolved bool) feehook.MarketState {
	return feehook.MarketState{Close: close, Resolved: resolved}
}
