package amm

import (
	"testing"

	"gno.land/p/gauge/amm"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

// price0Of returns the price that the accumulator of token0 adds per second at
// the current reserves.
func price0Of(poolId string) *uint256.Uint {
	r0, r1 := Reserves(poolId)
	return math.Div(new(uint256.Uint).Lsh(r1, amm.TwapScale), r0)
}

// expectAdvance checks that the accumulator grew from before by price for the
// given seconds and that the pool recorded the block time as its last update.
func expectAdvance(t *testing.T, poolId string, before, price *uint256.Uint, seconds int64) {
	t.Helper()
	want := math.Add(before, math.Mul(price, math.I64(seconds)))
	if got := Cumulative0(poolId); !got.Eq(want) {
		t.Fatalf("accumulator %s, want %s after %d seconds", got.String(), want.String(), seconds)
	}
	if TimestampLast(poolId) != nowUnix() {
		t.Fatalf("last update %d, block time %d", TimestampLast(poolId), nowUnix())
	}
}

// TestCallerCannotForgeTheAccumulator covers the clock of the price
// accumulator. A direct swap used to take its time from the caller, so one
// swap dated a million seconds ahead advanced the accumulator with no real
// second elapsed and drove the average over the real window to 9999 bps. The
// pool now reads the block time: a second swap in the same block adds nothing,
// the last update is the block time, and the average over the real window is
// the price that held during it.
func TestCallerCannotForgeTheAccumulator(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("forge-yes", "forge-no", "30")
	seedShares(cur, alice(), id0, id1, 3_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	start := nowUnix()
	AddLiquidity(cross(cur), alice(), id0, id1, "30",
		math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), alice())
	SwapExactIn(cross(cur), alice(), poolId, math.I64(900_000), uint256.Zero(), true, alice())
	before := Cumulative0(poolId)

	SwapExactIn(cross(cur), alice(), poolId, math.I64(100), uint256.Zero(), true, alice())
	if !Cumulative0(poolId).Eq(before) {
		t.Fatalf("the accumulator moved in the same block: %s to %s",
			before.String(), Cumulative0(poolId).String())
	}
	if TimestampLast(poolId) != start {
		t.Fatalf("last update %d, block time %d", TimestampLast(poolId), start)
	}

	testing.SkipHeights(1)
	twap := TwapBps(poolId, before, start, nowUnix())
	if spot := SpotPriceBps(poolId); twap != spot {
		t.Fatalf("average over the real window %d bps, price %d bps", twap, spot)
	}
}

// TestSwapAfterTheCloseIsHalted covers the close halt. A direct swap used to
// take its time from the caller, so after the close a swap at the real time was
// halted while the same swap dated before the close went through. The pool now
// reads the block time, so both swap forms are halted after the close, even
// though the fee at a time before the close is still an open fee.
func TestSwapAfterTheCloseIsHalted(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("halt-yes", "halt-no", "hook")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	closeAt := nowUnix() + 30
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "hook", "market-halt", closeAt, true, feeDefault())
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "hook",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice())
	r0, r1 := Reserves(poolId)

	testing.SkipHeights(20)
	if nowUnix() <= closeAt {
		t.Fatalf("block time %d is not past the close %d", nowUnix(), closeAt)
	}
	if CurrentFeeBps(poolId, closeAt-100) > math.BPS {
		t.Fatal("the pool is halted before its close")
	}
	mustAbort(t, "exact in after the close", func() {
		SwapExactIn(cross(cur), alice(), poolId, math.I64(100), uint256.Zero(), true, alice())
	})
	mustAbort(t, "exact out after the close", func() {
		SwapExactOut(cross(cur), alice(), poolId, math.I64(100), math.I64(1_000), true, alice())
	})
	if after0, after1 := Reserves(poolId); !after0.Eq(r0) || !after1.Eq(r1) {
		t.Fatal("a swap after the close moved the reserves")
	}
}

// TestAccumulatorAdvancesByTheElapsedBlockTime covers the price accumulator
// across blocks. Each update adds the price since the previous update times the
// block seconds in between, the last update is the block time, and the price
// history keeps one snapshot per block at its block time. A second swap in the
// same block adds nothing and records no snapshot.
func TestAccumulatorAdvancesByTheElapsedBlockTime(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("clock-yes", "clock-no", "clock")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "clock", "market-clock", nowUnix()+86_400, true, feeDefault())
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "clock",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice())
	if TimestampLast(poolId) != nowUnix() {
		t.Fatalf("last update %d, block time %d", TimestampLast(poolId), nowUnix())
	}

	// Twelve blocks of five seconds pass before the first swap.
	before, price := Cumulative0(poolId), price0Of(poolId)
	testing.SkipHeights(12)
	SwapExactIn(cross(cur), alice(), poolId, math.I64(4_000), uint256.Zero(), true, alice())
	expectAdvance(t, poolId, before, price, 60)
	firstSwap := nowUnix()

	before, price = Cumulative0(poolId), price0Of(poolId)
	testing.SkipHeights(1)
	SwapExactOut(cross(cur), alice(), poolId, math.I64(2_000), math.I64(10_000), false, alice())
	expectAdvance(t, poolId, before, price, 5)
	secondSwap := nowUnix()

	before, price = Cumulative0(poolId), price0Of(poolId)
	testing.SkipHeights(2)
	AddLiquidity(cross(cur), alice(), id0, id1, "clock",
		math.I64(10_000), math.I64(10_000), uint256.Zero(), uint256.Zero(), alice())
	expectAdvance(t, poolId, before, price, 10)

	before = Cumulative0(poolId)
	SwapExactIn(cross(cur), alice(), poolId, math.I64(1_000), uint256.Zero(), true, alice())
	if !Cumulative0(poolId).Eq(before) {
		t.Fatal("a second update in the same block advanced the accumulator")
	}

	// The two earlier swaps left one snapshot each, and the swap after the
	// deposit is the first swap of its block, so it records the third.
	history := PriceHistory(poolId)
	if len(history) != 3 {
		t.Fatalf("price history: %d", len(history))
	}
	if history[0].Timestamp != firstSwap || history[1].Timestamp != secondSwap ||
		history[2].Timestamp != nowUnix() {
		t.Fatalf("snapshot times %d %d %d, swaps at %d %d %d", history[0].Timestamp,
			history[1].Timestamp, history[2].Timestamp, firstSwap, secondSwap, nowUnix())
	}
	SwapExactIn(cross(cur), alice(), poolId, math.I64(1_000), uint256.Zero(), false, alice())
	if len(PriceHistory(poolId)) != 3 {
		t.Fatal("a second swap in the same block recorded a snapshot")
	}
}
