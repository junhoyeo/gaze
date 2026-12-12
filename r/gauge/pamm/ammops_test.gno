package pamm

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

var seedLiquidity = func(cur realm, t *testing.T, marketId string, amount int64, feeId string) {
	t.Helper()
	fund(cur, t, amount)
	mustFatalFree(t, func() {
		SplitAndAddLiquidity(cross(cur), marketId, math.I64(amount), feeId,
			uint256.Zero(), uint256.Zero(), uint256.Zero(), alice(), 0)
	})
}

func mustFatalFree(t *testing.T, fn func()) {
	t.Helper()
	if exc := revive(fn); exc != nil {
		t.Fatalf("unexpected abort: %v", exc)
	}
}

func TestBuyYesRoutesThroughAmm(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 7200
	marketId, noId := CreateMarket(cross(cur), "Buy yes", alice(), "ugnot", closeAt, false)
	seedLiquidity(cur, t, marketId, 1_000_000, "30")

	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 200_000)
	yesOut := BuyYes(cross(cur), marketId, math.I64(100_000), uint256.Zero(), uint256.Zero(),
		"30", bob(), 0)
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
	fund(cur, t, 200_000)
	noOut := BuyNo(cross(cur), marketId, math.I64(100_000), uint256.Zero(), uint256.Zero(),
		"30", bob(), 0)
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
	fund(cur, t, 200_000)
	yesOut := BuyYes(cross(cur), marketId, math.I64(100_000), uint256.Zero(), uint256.Zero(),
		"30", bob(), 0)

	// Sell half the position back.
	half := math.Div(yesOut, math.I64(2))
	collateralOut := SellYes(cross(cur), marketId, half, uint256.Zero(), uint256.Zero(), uint256.Zero(),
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
		lp, uint256.Zero(), uint256.Zero(), uint256.Zero(), alice(), 0)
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
		lp, uint256.Zero(), uint256.Zero(), uint256.Zero(), alice(), 0)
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
		SellYes(cross(cur), marketId, math.I64(1000), uint256.Zero(), uint256.Zero(), uint256.Zero(),
			"30", alice(), 0)
	})
}
