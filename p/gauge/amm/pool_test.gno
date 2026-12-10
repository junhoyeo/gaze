package amm

import (
	"testing"

	"gno.land/p/gauge/feehook"

	"gno.land/p/gauge/math"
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
	used0, used1, liquidity := p.AddLiquidity(a0, a1, uint256.Zero(), uint256.Zero(), 1000)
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
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 1000)
	out := p.SwapExactIn(math.I64(10_000), uint256.Zero(), true, 30, 1010)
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
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 1000)
	wantOut := math.I64(9_000)
	amountIn := p.AmountIn(wantOut, true, 30)
	if amountIn.IsZero() {
		t.Fatal("amountIn is zero")
	}
	q := NewPool("id0", "id1", "30")
	q.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 1000)
	gotOut := q.SwapExactIn(amountIn, uint256.Zero(), true, 30, 1010)
	if gotOut.Lt(wantOut) {
		t.Fatalf("exact out rounding: got %s, want at least %s", gotOut.String(), wantOut.String())
	}
}

func TestRemoveLiquidity(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	_, _, liquidity := p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 1000)
	a0, a1 := p.RemoveLiquidity(liquidity, uint256.Zero(), uint256.Zero())
	if a0.Lt(math.I64(999_000)) || a1.Lt(math.I64(999_000)) {
		t.Fatalf("unexpected removal amounts %s %s", a0.String(), a1.String())
	}
	if p.Supply.String() != "1000" {
		t.Fatalf("remaining supply: got %s, want 1000", p.Supply.String())
	}
}

func TestTwapAccumulator(t *testing.T) {
	p := NewPool("id0", "id1", "30")
	p.AddLiquidity(math.I64(1_000_000), math.I64(2_000_000), uint256.Zero(), uint256.Zero(), 1000)
	checkpoint := p.Price0Cumulative.Clone()
	stamp := int64(1000)
	p.Update(p.Reserve0, p.Reserve1, stamp+3600)
	twap := p.TwapBps(checkpoint, stamp, stamp+3600)
	// r1/r0 = 2, so probability of token0 is 2/3 = 6666 bps.
	if twap < 6660 || twap > 6672 {
		t.Fatalf("twap: got %d, want about 6666", twap)
	}
}

func TestHookFeeBootstrapDecays(t *testing.T) {
	p := NewPool("id0", "id1", "hook")
	p.Hook.Active = true
	p.Hook.YesIsToken0 = true
	p.Hook.Start = 0
	cfg := feehookDefaultForTest()
	p.Hook.Config = cfg
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 0)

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
	p.AddLiquidity(math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), 0)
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
