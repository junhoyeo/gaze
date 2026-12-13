package amm

import (
	"testing"

	"gno.land/p/gauge/amm"
	"gno.land/p/gauge/feehook"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

// yesBounds returns the YES probability of a pool at its current reserves in
// basis points, rounded up and rounded down, and its smaller reserve.
func yesBounds(poolId string, yesIs0 bool) (int64, int64, *uint256.Uint) {
	r0, r1 := Reserves(poolId)
	yes, no := r0, r1
	if !yesIs0 {
		yes, no = r1, r0
	}
	total := math.Add(yes, no)
	bps := math.I64(math.BPS)
	return math.ToInt64(math.MulDivUp(no, bps, total)), math.ToInt64(math.MulDiv(no, bps, total)), math.Min(r0, r1)
}

// expectVaultWindow checks a pool's vault window at the block time.
func expectVaultWindow(t *testing.T, label, poolId string, high, low int64, depth *uint256.Uint, ready bool) {
	t.Helper()
	gotHigh, gotLow, gotDepth, gotReady := VaultWindow(poolId)
	if gotHigh != high || gotLow != low || !gotDepth.Eq(depth) || gotReady != ready {
		t.Fatalf("%s: window %d %d %s %v, want %d %d %s %v", label, gotHigh, gotLow, gotDepth.String(),
			gotReady, high, low, depth.String(), ready)
	}
}

// openWindowMarket opens a market on a pool with the default policy without
// the price impact ceiling, so a test can swing the pool far in one swap.
func openWindowMarket(cur realm, id0, id1, feeId, marketId string, yesIsToken0 bool) {
	cfg := feehook.DefaultConfig()
	cfg.Flags = cfg.Flags &^ feehook.FlagPriceImpact
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, feeId, marketId, nowUnix()+86_400, yesIsToken0, cfg)
}

// TestVaultWindowNeedsAFullWindowOfLiquidity covers when a pool's vault window
// becomes ready: exactly amm.WindowSeconds after the first liquidity, at the
// block time. The empty pool before the deposit is not part of the history,
// and a read changes nothing.
func TestVaultWindowNeedsAFullWindowOfLiquidity(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("ready-yes", "ready-no", "ready")
	seedShares(cur, alice(), id0, id1, 2_000_000)
	openWindowMarket(cur, id0, id1, "ready", "market-ready", id0 == "ready-yes")
	expectVaultWindow(t, "market without liquidity", poolId, math.BPS, 0, uint256.Zero(), false)

	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "ready",
		math.I64(1_000_000), math.I64(600_000), uint256.Zero(), uint256.Zero(), alice())
	start := nowUnix()
	if start%amm.WindowInterval == 0 {
		t.Fatal("the deposit lands on an interval boundary, so the test shows nothing")
	}
	testing.SkipHeights(amm.WindowSeconds/5 - 1)
	expectVaultWindow(t, "five seconds early", poolId, math.BPS, 0, uint256.Zero(), false)
	testing.SkipHeights(1)
	if nowUnix() != start+amm.WindowSeconds {
		t.Fatalf("block time %d, want %d", nowUnix(), start+amm.WindowSeconds)
	}
	high, low, least := yesBounds(poolId, id0 == "ready-yes")
	cumulative := CumulativeAt(poolId)
	expectVaultWindow(t, "a full window after the deposit", poolId, high, low, least, true)
	if !CumulativeAt(poolId).Eq(cumulative) || TimestampLast(poolId) != start {
		t.Fatal("reading the window changed the pool")
	}
}

// TestVaultWindowSeesEverySwapOfTheBlock covers states that last no time:
// three swaps in one block swing YES up, down past where it started and back.
// The window keeps the peak and the trough, rounded outwards, and the least
// reserve of any of the states, in that block and in the next.
func TestVaultWindowSeesEverySwapOfTheBlock(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("swing-0", "swing-1", "swing")
	seedShares(cur, alice(), id0, id1, 5_000_000)
	openWindowMarket(cur, id0, id1, "swing", "market-swing", true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "swing",
		math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), alice())
	testing.SkipHeights(amm.WindowSeconds / 5)

	// YES is token0, so selling NO into the pool raises the YES probability.
	_, _, least := yesBounds(poolId, true)
	SwapExactIn(cross(cur), alice(), poolId, math.I64(1_500_000), uint256.Zero(), false, alice())
	peak, _, peakLeast := yesBounds(poolId, true)
	SwapExactIn(cross(cur), alice(), poolId, math.I64(2_500_000), uint256.Zero(), true, alice())
	_, trough, troughLeast := yesBounds(poolId, true)
	SwapExactIn(cross(cur), alice(), poolId, math.I64(600_000), uint256.Zero(), false, alice())
	_, _, endLeast := yesBounds(poolId, true)
	least = math.Min(math.Min(least, peakLeast), math.Min(troughLeast, endLeast))
	if peak < 8000 || trough > 2500 {
		t.Fatalf("the swaps swung YES to %d and %d only", peak, trough)
	}
	expectVaultWindow(t, "the block of the swings", poolId, peak, trough, least, true)
	testing.SkipHeights(1)
	expectVaultWindow(t, "the next block", poolId, peak, trough, least, true)
}

// TestVaultWindowDepthFallsOnRemovalAndStaysLow covers liquidity that leaves:
// a removal lowers the depth in its own block, and liquidity added back does
// not raise it until the interval of the removal leaves the window, less than
// one interval after amm.WindowSeconds. LP tokens are never held back.
func TestVaultWindowDepthFallsOnRemovalAndStaysLow(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("depth-0", "depth-1", "depth")
	seedShares(cur, alice(), id0, id1, 2_000_000)
	openWindowMarket(cur, id0, id1, "depth", "market-depth", true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, _, lp := AddLiquidity(cross(cur), alice(), id0, id1, "depth",
		math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), alice())
	testing.SkipHeights(amm.WindowSeconds / 5)
	expectVaultWindow(t, "before the removal", poolId, 5000, 5000, math.I64(1_000_000), true)

	RemoveLiquidity(cross(cur), alice(), poolId, math.Div(math.Mul(lp, math.I64(9)), math.I64(10)),
		uint256.Zero(), uint256.Zero(), alice())
	removedAt := nowUnix()
	_, _, low := yesBounds(poolId, true)
	if !low.Eq(math.I64(100_900)) {
		t.Fatalf("reserve after the removal: %s", low.String())
	}
	expectVaultWindow(t, "the block of the removal", poolId, 5000, 5000, low, true)
	testing.SkipHeights(1)
	AddLiquidity(cross(cur), alice(), id0, id1, "depth",
		math.I64(900_000), math.I64(900_000), uint256.Zero(), uint256.Zero(), alice())
	expectVaultWindow(t, "liquidity added back", poolId, 5000, 5000, low, true)

	gone := (removedAt/amm.WindowInterval + amm.WindowSlots) * amm.WindowInterval
	for nowUnix()+5 < gone {
		testing.SkipHeights(1)
	}
	expectVaultWindow(t, "the last block before the removal leaves", poolId, 5000, 5000, low, true)
	testing.SkipHeights(1)
	if nowUnix() != gone {
		t.Fatalf("block time %d, want %d", nowUnix(), gone)
	}
	_, _, refilled := yesBounds(poolId, true)
	expectVaultWindow(t, "the removal has left", poolId, 5000, 5000, refilled, true)
}

// TestVaultWindowStartsAgainWhenAMarketTurnsThePriceAround covers the price
// orientation. A pool without a market prices token0 as YES. A market whose
// YES is token1 opening on a pool that already holds liquidity turns the price
// around, so the window starts again and reports the new YES token. A market
// whose YES is token0 keeps the window.
func TestVaultWindowStartsAgainWhenAMarketTurnsThePriceAround(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("turn-1", "turn-0", "turn")
	keep0, keep1, _, keepId := PoolKey("keep-0", "keep-1", "turn")
	seedShares(cur, alice(), id0, id1, 3_000_000)
	seedShares(cur, alice(), keep0, keep1, 3_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "turn",
		math.I64(1_000_000), math.I64(3_000_000), uint256.Zero(), uint256.Zero(), alice())
	AddLiquidity(cross(cur), alice(), keep0, keep1, "turn",
		math.I64(1_000_000), math.I64(3_000_000), uint256.Zero(), uint256.Zero(), alice())
	testing.SkipHeights(amm.WindowSeconds / 5)
	expectVaultWindow(t, "token0 as YES", poolId, 7500, 7500, math.I64(1_000_000), true)

	openWindowMarket(cur, id0, id1, "turn", "market-turn", false)
	openWindowMarket(cur, keep0, keep1, "turn", "market-keep", true)
	expectVaultWindow(t, "turned around", poolId, math.BPS, 0, uint256.Zero(), false)
	expectVaultWindow(t, "kept", keepId, 7500, 7500, math.I64(1_000_000), true)
	testing.SkipHeights(amm.WindowSeconds/5 - 1)
	expectVaultWindow(t, "five seconds early", poolId, math.BPS, 0, uint256.Zero(), false)
	testing.SkipHeights(1)
	expectVaultWindow(t, "token1 as YES", poolId, 2500, 2500, math.I64(1_000_000), true)
}
