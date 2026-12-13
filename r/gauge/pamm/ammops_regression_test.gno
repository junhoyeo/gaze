package pamm

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/shares"
)

func TestExactCollateralSaleAfterPoolPriceMoves(cur realm, t *testing.T) {
	resetRealm()
	for i, sellYes := range []bool{true, false} {
		testing.SetRealm(testing.NewUserRealm(alice()))
		fund(cur, t, 1_000_000)
		marketId, noId, _ := CreateMarketAndSeed(cross(cur), "Exact sale after trade "+math.FormatI64(int64(i)),
			alice(), CollateralUgnot, nowUnix()+86400, false, math.I64(1_000_000), "30",
			uint256.Zero(), alice(), 0)
		testing.SetRealm(testing.NewUserRealm(bob()))
		fund(cur, t, 100_000)
		if sellYes {
			BuyYes(cross(cur), marketId, math.I64(100_000), uint256.Zero(), uint256.Zero(), "30", bob(), 0)
		} else {
			BuyNo(cross(cur), marketId, math.I64(100_000), uint256.Zero(), uint256.Zero(), "30", bob(), 0)
		}
		inId := marketId
		if !sellYes {
			inId = noId
		}
		beforeInput := shares.BalanceOf(bob(), inId)
		beforeYes := shares.BalanceOf(pammAddr(), marketId)
		beforeNo := shares.BalanceOf(pammAddr(), noId)
		beforeCoins := coinOf(bob())
		var spent, out *uint256.Uint
		if sellYes {
			spent, out = SellYesForExactCollateral(cross(cur), marketId, math.I64(10_000), math.I64(100_000),
				uint256.Zero(), "30", bob(), 0)
		} else {
			spent, out = SellNoForExactCollateral(cross(cur), marketId, math.I64(10_000), math.I64(100_000),
				uint256.Zero(), "30", bob(), 0)
		}
		eqUint(t, "exact output after price movement", out, 10_000)
		if coinOf(bob())-beforeCoins != 10_000 {
			t.Fatal("recipient did not receive the requested collateral")
		}
		if !math.Sub(beforeInput, shares.BalanceOf(bob(), inId)).Eq(spent) {
			t.Fatal("reported input differs from shares spent")
		}
		if !spent.Lt(math.I64(20_000)) {
			t.Fatal("fixture did not exercise a swap with input below output")
		}
		if !shares.BalanceOf(pammAddr(), marketId).Eq(beforeYes) || !shares.BalanceOf(pammAddr(), noId).Eq(beforeNo) {
			t.Fatal("exact sale left shares in PAMM")
		}
	}
}

func TestSplitAndAddLiquidityRefundsUnusedPoolShares(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(cur, t, 1_000_000)
	marketId, noId, _ := CreateMarketAndSeed(cross(cur), "Liquidity after imbalance", alice(), CollateralUgnot,
		nowUnix()+86400, false, math.I64(1_000_000), "30", uint256.Zero(), alice(), 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 100_000)
	BuyYes(cross(cur), marketId, math.I64(100_000), uint256.Zero(), uint256.Zero(), "30", bob(), 0)
	id0, _, _, poolId := PoolKey(marketId, "30")
	r0, r1 := amm.Reserves(poolId)
	if r0.Eq(r1) {
		t.Fatal("fixture needs unequal reserves")
	}
	beforeYes := shares.BalanceOf(bob(), marketId)
	beforeNo := shares.BalanceOf(bob(), noId)
	beforePammYes := shares.BalanceOf(pammAddr(), marketId)
	beforePammNo := shares.BalanceOf(pammAddr(), noId)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(cur, t, 100_000)
	SplitAndAddLiquidity(cross(cur), marketId, math.I64(100_000), "30", uint256.Zero(),
		uint256.Zero(), uint256.Zero(), bob(), 0)
	a0, a1 := amm.Reserves(poolId)
	usedYes := math.Sub(a0, r0)
	usedNo := math.Sub(a1, r1)
	if id0 == noId {
		usedYes, usedNo = usedNo, usedYes
	}
	refundYes := math.Sub(shares.BalanceOf(bob(), marketId), beforeYes)
	refundNo := math.Sub(shares.BalanceOf(bob(), noId), beforeNo)
	eqUint(t, "YES used plus refunded", math.Add(usedYes, refundYes), 100_000)
	eqUint(t, "NO used plus refunded", math.Add(usedNo, refundNo), 100_000)
	if refundYes.IsZero() && refundNo.IsZero() {
		t.Fatal("imbalanced deposit returned no unused shares")
	}
	if !shares.BalanceOf(pammAddr(), marketId).Eq(beforePammYes) ||
		!shares.BalanceOf(pammAddr(), noId).Eq(beforePammNo) {
		t.Fatal("PAMM retained an unused liquidity contribution")
	}
}

func createOrderedMarket(cur realm, t *testing.T, yesFirst bool, label string) string {
	t.Helper()
	for i := int64(0); i < 128; i++ {
		description := label + " " + math.FormatI64(i)
		id := GetMarketId(description, alice(), CollateralUgnot)
		if (id < GetNoId(id)) == yesFirst {
			marketId, _ := CreateMarket(cross(cur), description, alice(), CollateralUgnot, nowUnix()+86400, true)
			return marketId
		}
	}
	t.Fatal("could not select token orientation")
	return ""
}

func TestLiquidityRemovalPreservesOutcomeOrientation(cur realm, t *testing.T) {
	resetRealm()
	for orientation, yesFirst := range []bool{true, false} {
		for mode := int64(0); mode < 3; mode++ {
			testing.SetRealm(testing.NewUserRealm(alice()))
			label := "Oriented removal " + math.FormatI64(int64(orientation)) + " " + math.FormatI64(mode)
			marketId := createOrderedMarket(cur, t, yesFirst, label)
			noId := GetMarket(marketId).NoId
			seedLiquidity(cur, t, marketId, 1_000_000, "30")
			testing.SetRealm(testing.NewUserRealm(bob()))
			fund(cur, t, 100_000)
			BuyYes(cross(cur), marketId, math.I64(100_000), uint256.Zero(), uint256.Zero(), "30", bob(), 0)
			_, _, _, poolId := PoolKey(marketId, "30")
			lp := shares.BalanceOf(alice(), amm.LpId(poolId))
			r0, r1 := amm.Reserves(poolId)
			a0 := math.MulDiv(lp, r0, amm.LpSupply(poolId))
			a1 := math.MulDiv(lp, r1, amm.LpSupply(poolId))
			yesAmount, noAmount := a0, a1
			if !yesFirst {
				yesAmount, noAmount = a1, a0
			}
			testing.SetRealm(testing.NewUserRealm(alice()))
			wantCollateral := math.Min(yesAmount, noAmount)
			wantYes := math.Sub(yesAmount, wantCollateral)
			wantNo := math.Sub(noAmount, wantCollateral)
			if mode != 0 {
				CloseMarket(cross(cur), marketId)
				Resolve(cross(cur), marketId, mode == 1)
				if mode == 1 {
					wantCollateral, wantYes, wantNo = yesAmount, uint256.Zero(), noAmount
				} else {
					wantCollateral, wantYes, wantNo = noAmount, yesAmount, uint256.Zero()
				}
			}
			beforeCoins := coinOf(alice())
			beforeYes := shares.BalanceOf(alice(), marketId)
			beforeNo := shares.BalanceOf(alice(), noId)
			out, dustYes, dustNo := RemoveLiquidityToCollateral(cross(cur), marketId, "30", lp,
				uint256.Zero(), uint256.Zero(), wantCollateral, alice(), 0)
			if !out.Eq(wantCollateral) || !dustYes.Eq(wantYes) || !dustNo.Eq(wantNo) {
				t.Fatalf("wrong oriented removal amounts: %s %s %s", out.String(), dustYes.String(), dustNo.String())
			}
			if coinOf(alice())-beforeCoins != math.ToInt64(out) ||
				!math.Sub(shares.BalanceOf(alice(), marketId), beforeYes).Eq(dustYes) ||
				!math.Sub(shares.BalanceOf(alice(), noId), beforeNo).Eq(dustNo) {
				t.Fatal("removal balances differ from returned amounts")
			}
		}
	}
}

func TestTradingPreservesBootstrapStart(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Stable bootstrap clock", alice(), CollateralUgnot, nowUnix()+86400, true)
	seedLiquidity(cur, t, marketId, 1_000_000, "30")
	start := nowUnix() - GetMarketFeeConfig(marketId).BootstrapWindow - 60
	AdjustBootstrapStart(cross(cur), marketId, "30", start)
	_, _, _, poolId := PoolKey(marketId, "30")
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 10_000)
	BuyYes(cross(cur), marketId, math.I64(10_000), uint256.Zero(), uint256.Zero(), "30", bob(), 0)
	if amm.BootstrapStartOf(poolId) != start {
		t.Fatal("trading restarted the bootstrap window")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	CloseMarket(cross(cur), marketId)
	Resolve(cross(cur), marketId, true)
	EnsurePool(cross(cur), marketId, "30")
	if amm.BootstrapStartOf(poolId) != start || !amm.GetPool(poolId).Hook.State.Resolved ||
		amm.CurrentFeeBps(poolId, nowUnix()) <= math.BPS {
		t.Fatal("ensuring a resolved pool changed its launch or lifecycle state")
	}
	latePool := EnsurePool(cross(cur), marketId, "50")
	if !amm.GetPool(latePool).Hook.State.Resolved {
		t.Fatal("new fee tier lost the resolved state")
	}
}
