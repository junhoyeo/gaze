package amm

import (
	"testing"

	"gno.land/p/gauge/feehook"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

// TestCumulativePriceAccumulatesAcrossSwaps covers the price accumulator. ZAMM
// adds the price multiplied by the elapsed time to the accumulator, so two
// swaps at different times must leave a larger accumulator than one, and a TWAP
// that starts from a later checkpoint must still be a valid probability. An
// implementation that assigns instead of adding passes a single swap test and
// fails this one.
func TestCumulativePriceAccumulatesAcrossSwaps(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("cum-yes", "cum-no", "cum")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "cum",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice(), 1_000)

	first := Cumulative0(poolId)
	if !first.IsZero() {
		t.Fatalf("fresh accumulator: %s", first.String())
	}

	SwapExactIn(cross(cur), alice(), poolId, math.I64(4_000), uint256.Zero(), true, alice(), 2_000, 2)
	afterFirst := Cumulative0(poolId)
	if afterFirst.IsZero() {
		t.Fatal("the first swap did not advance the accumulator")
	}

	// A second swap an hour later must add to the same accumulator.
	SwapExactIn(cross(cur), alice(), poolId, math.I64(4_000), uint256.Zero(), true, alice(), 5_600, 3)
	afterSecond := Cumulative0(poolId)
	if !afterSecond.Gt(afterFirst) {
		t.Fatalf("the accumulator was replaced instead of advanced: %s then %s",
			afterFirst.String(), afterSecond.String())
	}

	// The window of the second leg alone is priced from the later checkpoint,
	// and the price of the first leg from the start, so both are valid
	// probabilities rather than underflows.
	whole := TwapBps(poolId, first, 1_000, 5_600)
	if whole < 1 || whole > 9999 {
		t.Fatalf("twap over both legs: %d", whole)
	}
	secondLeg := TwapBps(poolId, afterFirst, 2_000, 5_600)
	if secondLeg < 1 || secondLeg > 9999 {
		t.Fatalf("twap over the second leg: %d", secondLeg)
	}
	// The first swap sells YES into the pool, so the probability of YES must not
	// rise above the even odds that the pool started at.
	if whole > 5000 {
		t.Fatalf("twap moved the wrong way: %d", whole)
	}
}

// TestPriceImpactCeilingIsEnforcedInsideTheAmm covers the ceiling that the
// source hook applies after every swap. The pool realm enforces it before any
// inventory moves, so a direct market buy cannot bypass the router check.
func TestPriceImpactCeilingIsEnforcedInsideTheAmm(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("impact-yes", "impact-no", "impact")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "impact", "impact-market", nowUnix()+7200, true,
		feehook.DefaultConfig(), nowUnix())
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "impact",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice(), nowUnix())

	// A small order stays inside the twelve point ceiling of the default policy.
	SwapExactIn(cross(cur), alice(), poolId, math.I64(4_000), uint256.Zero(), true, alice(),
		nowUnix(), 2)

	// An order that would move the probability by more than twelve points is
	// rejected by the pool itself.
	mustAbort(t, "exact in above the ceiling", func() {
		SwapExactIn(cross(cur), alice(), poolId, math.I64(300_000), uint256.Zero(), true,
			alice(), nowUnix(), 3)
	})
	mustAbort(t, "exact out above the ceiling", func() {
		SwapExactOut(cross(cur), alice(), poolId, math.I64(200_000), math.I64(400_000), true,
			alice(), nowUnix(), 4)
	})

	// The reserves did not move from the rejected swaps.
	r0, r1 := Reserves(poolId)
	if r0.String() != "504000" {
		t.Fatalf("reserve0: %s", r0.String())
	}
	if r1.String() != "496062" {
		t.Fatalf("reserve1: %s", r1.String())
	}
}

// TestPriceImpactCanBeDisabled covers a policy whose price impact flag is off.
// Such a pool accepts an order that the default policy would reject, which is
// the same switch the source hook exposes.
func TestPriceImpactCanBeDisabled(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("nolimit-yes", "nolimit-no", "nolimit")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	cfg := feehook.DefaultConfig()
	cfg.Flags = cfg.Flags &^ feehook.FlagPriceImpact
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "nolimit", "nolimit-market", nowUnix()+7200, true, cfg,
		nowUnix())
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "nolimit",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice(), nowUnix())

	out := SwapExactIn(cross(cur), alice(), poolId, math.I64(300_000), uint256.Zero(), true,
		alice(), nowUnix(), 2)
	if out.IsZero() {
		t.Fatal("a pool without the ceiling rejected the swap")
	}
}

// TestPolicyViews covers the pool policy queries that replace the manager views
// of the source hook.
func TestPolicyViews(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("view2-yes", "view2-no", "view2")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "view2", "view2-market", 9_000, true,
		feehook.DefaultConfig(), 1_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "view2",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice(), 1_000)

	if MarketIdOf(poolId) != "view2-market" {
		t.Fatalf("market id: %s", MarketIdOf(poolId))
	}
	if BootstrapStartOf(poolId) != 1_000 {
		t.Fatalf("bootstrap start: %d", BootstrapStartOf(poolId))
	}
	window, close := CloseWindowOf(poolId)
	if window != feehook.DefaultConfig().CloseWindow || close != 9_000 {
		t.Fatalf("close window %d close %d", window, close)
	}

	r0, r1, price, fee, supply := PoolState(poolId, 1_000)
	if r0.String() != "500000" || r1.String() != "500000" {
		t.Fatalf("reserves: %s %s", r0.String(), r1.String())
	}
	if price != 5000 {
		t.Fatalf("price: %d", price)
	}
	if fee <= 0 || fee > 300 {
		t.Fatalf("fee: %d", fee)
	}
	if supply.IsZero() {
		t.Fatal("no lp supply")
	}

	// Two swaps at different heights record two snapshots.
	SwapExactIn(cross(cur), alice(), poolId, math.I64(4_000), uint256.Zero(), true, alice(), 2_000, 2)
	SwapExactIn(cross(cur), alice(), poolId, math.I64(4_000), uint256.Zero(), false, alice(), 2_100, 3)
	history := PriceHistory(poolId)
	if len(history) != 2 {
		t.Fatalf("price history: %d", len(history))
	}
	if history[1].Timestamp <= history[0].Timestamp {
		t.Fatal("history is not ordered")
	}
	if history[0].PriceBps < 1 || history[0].PriceBps > 9999 {
		t.Fatalf("history price: %d", history[0].PriceBps)
	}
	if v := Volatility(poolId, 2_100); v < 0 {
		t.Fatalf("volatility: %d", v)
	}
}

// TestPolicyChangesAreRestricted covers the permission of a policy change: only
// the realm that owns the market lifecycle may rebase a launch window.
func TestPolicyChangesAreRestricted(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("perm-yes", "perm-no", "perm")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "perm", "perm-market", nowUnix()+7200, true,
		feehook.DefaultConfig(), nowUnix())
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "perm",
		math.I64(100_000), math.I64(100_000), uint256.Zero(), uint256.Zero(), alice(), nowUnix())

	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "user policy change", func() {
		SetPolicy(cross(cur), poolId, feehook.DefaultConfig())
	})
	mustAbort(t, "user bootstrap rebase", func() {
		SetBootstrapStart(cross(cur), poolId, nowUnix())
	})

	// The market realm may rebase the window.
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	SetBootstrapStart(cross(cur), poolId, 4_242)
	if BootstrapStartOf(poolId) != 4_242 {
		t.Fatalf("bootstrap start: %d", BootstrapStartOf(poolId))
	}
}
