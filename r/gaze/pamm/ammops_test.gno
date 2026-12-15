package pamm

import (
	"chain/banker"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

var seedLiquidity = func(cur realm, t *testing.T, marketId string, amount int64, feeId string) {
	t.Helper()
	fund(cur, t, amount)
	SplitAndAddLiquidity(cross(cur), marketId, amount, feeId, 0, 0, 0, alice(), 0)
	noFunds()
}

func TestBuyYesRoutesThroughAmm(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 7200
	marketId, noId := CreateMarket(cross(cur), "Buy yes", alice(), "ugnot", closeAt, false)
	seedLiquidity(cur, t, marketId, 1_000_000, "30")

	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	yesOut := BuyYes(cross(cur), marketId, 100_000, 0, 0, "30", bob(), 0)
	if yesOut.Lte(math.I64(100_000)) {
		t.Fatalf("buy yes should receive more than the split: %s", yesOut.String())
	}
	if !shares.BalanceOf(bob(), marketId).Eq(yesOut) {
		t.Fatal("yes balance mismatch")
	}
	// The split leg minted NO for the pool and swapped all of it away, so bob
	// holds no NO from this trade.
	if !shares.BalanceOf(bob(), noId).IsZero() {
		t.Fatalf("unexpected no balance: %s", shares.BalanceOf(bob(), noId).String())
	}
}

func TestBuyNoRoutesThroughAmm(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 7200
	marketId, _ := CreateMarket(cross(cur), "Buy no", alice(), "ugnot", closeAt, false)
	seedLiquidity(cur, t, marketId, 1_000_000, "30")

	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	noOut := BuyNo(cross(cur), marketId, 100_000, 0, 0, "30", bob(), 0)
	if noOut.Lte(math.I64(100_000)) {
		t.Fatalf("buy no should receive more than the split: %s", noOut.String())
	}
}

func TestSellYesReturnsCollateral(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 7200
	marketId, _ := CreateMarket(cross(cur), "Sell yes", alice(), "ugnot", closeAt, false)
	seedLiquidity(cur, t, marketId, 1_000_000, "30")

	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	yesOut := BuyYes(cross(cur), marketId, 100_000, 0, 0, "30", bob(), 0)

	// Sell half the position back.
	half := math.Div(yesOut, math.I64(2))
	collateralOut := SellYes(cross(cur), marketId, math.ToInt64(half), 0, 0, 0,
		"30", bob(), 0)
	if collateralOut.IsZero() {
		t.Fatal("no collateral returned")
	}
	if collateralOut.Gt(half) {
		t.Fatalf("sale returned more than the shares sold: %s", collateralOut.String())
	}
	if shares.BalanceOf(bob(), marketId).Eq(yesOut) {
		t.Fatal("yes position unchanged after sale")
	}
}

func TestRemoveLiquidityToCollateralUnresolved(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 7200
	marketId, _ := CreateMarket(cross(cur), "Remove liquidity", alice(), "ugnot", closeAt, false)
	seedLiquidity(cur, t, marketId, 1_000_000, "30")

	_, _, _, poolId := PoolKey(marketId, "30")
	lp := shares.BalanceOf(alice(), "lp:"+poolId)
	if lp.IsZero() {
		t.Fatal("no lp position")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	before := realmBalance()
	collateralOut, leftoverYes, leftoverNo := RemoveLiquidityToCollateral(cross(cur), marketId, "30",
		math.ToInt64(lp), 0, 0, 0, alice(), 0)
	after := realmBalance()
	if before-after != math.ToInt64(collateralOut) {
		t.Fatalf("realm paid %d, reported %s", before-after, collateralOut.String())
	}
	if !leftoverYes.IsZero() || !leftoverNo.IsZero() {
		t.Fatalf("unexpected dust: %s %s", leftoverYes.String(), leftoverNo.String())
	}
	if !shares.BalanceOf(alice(), "lp:"+poolId).IsZero() {
		t.Fatal("lp not burned")
	}
}

func TestRemoveLiquidityResolvedPaysWinningSide(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 5
	marketId, _ := CreateMarket(cross(cur), "Resolved liquidity", alice(), "ugnot", closeAt, false)
	seedLiquidity(cur, t, marketId, 1_000_000, "30")
	_, _, _, poolId := PoolKey(marketId, "30")
	lp := shares.BalanceOf(alice(), "lp:"+poolId)

	testing.SkipHeights(2)
	Resolve(cross(cur), marketId, true)
	before := realmBalance()
	collateralOut, _, _ := RemoveLiquidityToCollateral(cross(cur), marketId, "30",
		math.ToInt64(lp), 0, 0, 0, alice(), 0)
	after := realmBalance()
	if collateralOut.IsZero() {
		t.Fatal("no collateral out")
	}
	if before-after != math.ToInt64(collateralOut) {
		t.Fatalf("realm paid %d, reported %s", before-after, collateralOut.String())
	}
}

func TestSellAfterCloseRejected(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 7200
	marketId, _ := CreateMarket(cross(cur), "Sell closed", alice(), "ugnot", closeAt, true)
	seedLiquidity(cur, t, marketId, 1_000_000, "30")
	testing.SetRealm(testing.NewUserRealm(alice()))
	CloseMarket(cross(cur), marketId)
	mustFatal(t, "sell after close", func() {
		SellYes(cross(cur), marketId, 1000, 0, 0, 0,
			"30", alice(), 0)
	})
}

func TestWalletNoSaleChecksLimitsBeforeMovingShares(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	id, noId := CreateMarket(cross(cur), "NO wallet sale", alice(), "ugnot", nowUnix()+7200, false)
	seedLiquidity(cur, t, id, 1_000_000, "30")
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	noOut := BuyNo(cross(cur), id, 100_000, 0, 0, "30", bob(), 0)
	mustAbortWith(t, "negative minimum", "negative", func() {
		SellNo(cross(cur), id, 10_000, 0, 0, -1, "30", alice(), 0)
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "negative swap maximum", "negative", func() {
		SellNoForExactCollateral(cross(cur), id, 1_000, 0, -1, "30", alice(), 0)
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	if !shares.BalanceOf(bob(), noId).Eq(noOut) {
		t.Fatal("bad limits moved shares")
	}
	before := banker.NewReadonlyBanker().GetCoin(alice(), "ugnot")
	paid := SellNo(cross(cur), id, 10_000, 4_000, 1, 1, "30", alice(), 0)
	if paid.IsZero() || banker.NewReadonlyBanker().GetCoin(alice(), "ugnot")-before != math.ToInt64(paid) {
		t.Fatal("the named payee did not receive the merged collateral")
	}
	spent := math.Sub(noOut, shares.BalanceOf(bob(), noId))
	if !spent.Eq(math.Add(math.I64(4_000), paid)) {
		t.Fatal("unpaired NO shares were not returned to the seller")
	}
}

// TestWalletYesExactSaleAndExitCheckLimits covers the two wallet limits that
// the NO sale test above leaves out: the most YES shares an exact output sale
// may spend, and the liquidity of an exit to collateral. A negative value
// aborts before a share or an LP token moves.
func TestWalletYesExactSaleAndExitCheckLimits(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	id, _ := CreateMarket(cross(cur), "YES wallet limits", alice(), "ugnot", nowUnix()+7200, false)
	seedLiquidity(cur, t, id, 1_000_000, "30")
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	Split(cross(cur), id, 100_000, bob())
	noFunds()
	_, _, _, poolId := PoolKey(id, "30")
	lp := shares.BalanceOf(alice(), "lp:"+poolId)

	mustAbortWith(t, "negative maxYesIn", "VALIDATION maxIn is negative", func() {
		SellYesForExactCollateral(cross(cur), id, 1_000, -1, 0, "30", bob(), 0)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "negative exit liquidity", "VALIDATION liquidity is negative", func() {
		RemoveLiquidityToCollateral(cross(cur), id, "30", -1, 0, 0, 0, alice(), 0)
	})
	eqUint(t, "bob's YES", shares.BalanceOf(bob(), id), 100_000)
	if !shares.BalanceOf(alice(), "lp:"+poolId).Eq(lp) {
		t.Fatal("a negative exit moved LP tokens")
	}
}
