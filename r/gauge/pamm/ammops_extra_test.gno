package pamm

import (
	"testing"

	"chain/banker"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/shares"
)

// eqUint compares a uint256 result with an int64 expectation.
func eqUint(t *testing.T, label string, got *uint256.Uint, want int64) {
	t.Helper()
	if got.String() != math.I64(want).String() {
		t.Fatalf("%s: got %s, want %d", label, got.String(), want)
	}
}

// coinOf returns the collateral balance of an account.
func coinOf(who address) int64 {
	return banker.NewReadonlyBanker().GetCoin(who, CollateralUgnot)
}

// TestSellYesForExactCollateral covers the exact output sale: the seller receives
// exactly the requested collateral.
func TestSellYesForExactCollateral(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(cur, t, 1_000_000)
	marketId, _, _ := CreateMarketAndSeed(cross(cur), "Exact yes market", alice(), CollateralUgnot,
		nowUnix()+7200, false, math.I64(1_000_000), "30", uint256.Zero(), alice(), 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	Split(cross(cur), marketId, math.I64(100_000), bob())
	eqUint(t, "bob yes", shares.BalanceOf(bob(), marketId), 100_000)

	before := coinOf(bob())
	yesIn, out := SellYesForExactCollateral(cross(cur), marketId, math.I64(20_000),
		math.I64(100_000), uint256.Zero(), "30", bob(), 0)
	eqUint(t, "collateral out", out, 20_000)
	if coinOf(bob())-before != 20_000 {
		t.Fatalf("bob received %d", coinOf(bob())-before)
	}
	if !yesIn.Gt(math.I64(20_000)) {
		t.Fatalf("the sale consumed %s yes", yesIn.String())
	}
}

// TestSellNoForExactCollateral covers the NO side twin.
func TestSellNoForExactCollateral(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(cur, t, 1_000_000)
	marketId, noId, _ := CreateMarketAndSeed(cross(cur), "Exact no market", alice(),
		CollateralUgnot, nowUnix()+7200, false, math.I64(1_000_000), "30", uint256.Zero(),
		alice(), 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	Split(cross(cur), marketId, math.I64(100_000), bob())

	_, out := SellNoForExactCollateral(cross(cur), marketId, math.I64(10_000),
		math.I64(100_000), uint256.Zero(), "30", bob(), 0)
	eqUint(t, "collateral out", out, 10_000)
	if shares.BalanceOf(bob(), noId).Gte(math.I64(100_000)) {
		t.Fatal("the NO position was not spent")
	}
}

// TestExactCollateralGuards covers the input bound of the exact output sale.
func TestExactCollateralGuards(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(cur, t, 1_000_000)
	marketId, _, _ := CreateMarketAndSeed(cross(cur), "Exact guard market", alice(),
		CollateralUgnot, nowUnix()+7200, false, math.I64(1_000_000), "30", uint256.Zero(),
		alice(), 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	Split(cross(cur), marketId, math.I64(100_000), bob())

	// A maximum input below the collateral itself can never succeed.
	mustFatal(t, "input bound below the output", func() {
		SellYesForExactCollateral(cross(cur), marketId, math.I64(20_000), math.I64(10_000),
			uint256.Zero(), "30", bob(), 0)
	})
}

// TestBatchMarketViews covers the paged market queries.
func TestBatchMarketViews(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	first, noId := CreateMarket(cross(cur), "View one", alice(), CollateralUgnot,
		nowUnix()+7200, false)
	second, _ := CreateMarket(cross(cur), "View two", alice(), CollateralUgnot,
		nowUnix()+7200, false)

	views := GetMarkets(0, 10)
	if len(views) != 2 || views[0].Id != first || views[1].Id != second {
		t.Fatalf("market page: %d", len(views))
	}
	if views[0].NoId != noId || views[0].Description != "View one" {
		t.Fatalf("first view: %s", views[0].Description)
	}
	if len(GetMarkets(1, 1)) != 1 {
		t.Fatal("page offset is wrong")
	}
	byIds := GetMarketsByIds([]string{second, "missing"})
	if len(byIds) != 1 || byIds[0].Id != second {
		t.Fatalf("markets by id: %d", len(byIds))
	}

	// The user position view follows the holder index.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 10_000)
	Split(cross(cur), first, math.I64(10_000), bob())
	positions := GetUserPositions(bob(), 0, 10)
	if len(positions) != 1 {
		t.Fatalf("user positions: %d", len(positions))
	}
	eqUint(t, "yes balance", positions[0].YesBalance, 10_000)
	eqUint(t, "claimable", positions[0].Claimable, 0)
	if !positions[0].Open {
		t.Fatal("the market should be open")
	}

	// The pool of a market without liquidity has no policy yet, so the state view
	// is asked after the pool is opened.
	EnsurePool(cross(cur), first, "30")
	if _, _, price, _, supply := GetPoolState(first, "30", nowUnix()); !supply.IsZero() {
		t.Fatalf("empty pool supply: %s at %d", supply.String(), price)
	}
}

// TestPoolStateView covers the pool state wrapper on a seeded market.
func TestPoolStateView(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(cur, t, 100_000)
	marketId, _, _ := CreateMarketAndSeed(cross(cur), "State view market", alice(),
		CollateralUgnot, nowUnix()+7200, false, math.I64(100_000), "30", uint256.Zero(),
		alice(), 0)

	r0, r1, price, fee, supply := GetPoolState(marketId, "30", nowUnix())
	eqUint(t, "reserve0", r0, 100_000)
	eqUint(t, "reserve1", r1, 100_000)
	if price != 5000 {
		t.Fatalf("price: %d", price)
	}
	if fee <= 0 || fee > 300 {
		t.Fatalf("fee: %d", fee)
	}
	if supply.IsZero() {
		t.Fatal("supply")
	}
	open, halted := GetMarketStatus(marketId, nowUnix())
	if !open || halted {
		t.Fatalf("status: open %v halted %v", open, halted)
	}
	_ = amm.LpId("")
}
