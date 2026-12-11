package pmrouter

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

func TestSellOrderPartialFillsReconcileToTotal(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Sell order cumulative payment", 0)
	mintShares(cur, t, marketId, 300, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, math.I64(300), math.I64(100),
		nowUnix()+3600, true, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(34)
	_, paid := FillOrder(cross(cur), hash, math.I64(100), bob())
	eqUint(t, "first cumulative payment", paid, 34)

	// Claiming between fills must not change the pricing history.
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, claimed := ClaimProceeds(cross(cur), hash, alice())
	eqUint(t, "first proceeds", claimed, 34)
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundLayer(66)
	_, paid = FillOrder(cross(cur), hash, math.I64(200), carol())
	eqUint(t, "remaining payment", paid, 66)
	eqUint(t, "total paid", GetOrder(hash).CollateralFilled, 100)
	if IsOrderActive(hash) {
		t.Fatal("completed order is active")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, claimed = ClaimProceeds(cross(cur), hash, alice())
	eqUint(t, "remaining proceeds", claimed, 66)
}

func TestSellOrderCarriesRoundingAcrossSmallFills(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Sell order rounding carry", 0)
	mintShares(cur, t, marketId, 9, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, math.I64(9), math.I64(4),
		nowUnix()+3600, true, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	// Buying eight would collect the full four coins while leaving a ninth
	// share unpriced. The maker can still be filled in three equal chunks.
	fundLayer(4)
	mustAbort(t, "partial fill leaves an unpriced share", func() {
		FillOrder(cross(cur), hash, math.I64(8), bob())
	})
	wants := []int64{2, 1, 1}
	for i, want := range wants {
		if i == 1 {
			mustAbort(t, "rounded payment must increase", func() {
				FillOrder(cross(cur), hash, math.I64(1), bob())
			})
		}
		fundLayer(want)
		_, paid := FillOrder(cross(cur), hash, math.I64(3), bob())
		eqUint(t, "incremental payment", paid, want)
	}
	eqUint(t, "aggregate rounding", GetOrder(hash).CollateralFilled, 4)
	eqUint(t, "all shares delivered", shares.BalanceOf(bob(), marketId), 9)
}

func TestCombinedBuyUsesFractionalOrderPrice(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Combined fractional order price", 0)
	mintShares(cur, t, marketId, 100, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, math.I64(100), math.I64(20),
		nowUnix()+3600, true, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(20)
	total, fromBook := FillOrdersThenSwap(cross(cur), marketId, true, true, math.I64(20),
		uint256.Zero(), math.I64(100), bob(), 0)
	eqUint(t, "shares bought", total, 100)
	eqUint(t, "book quantity", fromBook, 100)
	eqUint(t, "order payment", GetOrder(hash).CollateralFilled, 20)
}

func TestCombinedSalesPayCollateralOnBothSides(cur realm, t *testing.T) {
	resetRealm()
	for i, isYes := range []bool{true, false} {
		marketId := newMarket(cur, t, "Combined collateral sale "+math.FormatI64(int64(i)), 500_000)
		mintShares(cur, t, marketId, 1_000, bob())
		testing.SetRealm(testing.NewUserRealm(alice()))
		fundLayer(100)
		hash := MakeOrder(cross(cur), marketId, isYes, true, math.I64(200), math.I64(100),
			nowUnix()+3600, true, alice())
		beforeYes := shares.BalanceOf(orderLayerAddr(), marketId)
		beforeNo := shares.BalanceOf(orderLayerAddr(), pamm.GetMarket(marketId).NoId)
		testing.SetRealm(testing.NewUserRealm(bob()))
		before := coinOf(carol())
		total, fromBook := FillOrdersThenSwap(cross(cur), marketId, isYes, false, math.I64(1_000),
			uint256.Zero(), math.I64(100), carol(), 0)
		eqUint(t, "shares filled by book", fromBook, 200)
		if total.Lte(math.I64(100)) {
			t.Fatal("AMM remainder produced no collateral")
		}
		if coinOf(carol())-before != math.ToInt64(total) {
			t.Fatal("reported sale output differs from collateral received")
		}
		// Only the shares acquired by the maker's buy order remain in escrow.
		wantYes := beforeYes
		wantNo := beforeNo
		if isYes {
			wantYes = math.Add(wantYes, math.I64(200))
		} else {
			wantNo = math.Add(wantNo, math.I64(200))
		}
		if !shares.BalanceOf(orderLayerAddr(), marketId).Eq(wantYes) ||
			!shares.BalanceOf(orderLayerAddr(), pamm.GetMarket(marketId).NoId).Eq(wantNo) {
			t.Fatal("sale left unmatched shares in the order layer")
		}
		eqUint(t, "maker shares", GetOrder(hash).ClaimableShares, 200)
	}
}
