package pmrouter

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
)

func layerBalance() int64 {
	return coinOf(orderLayerAddr())
}

// TestMakeOrderRequiresTheExactCollateral is the owner's reproduction: a buy
// order that escrows 40 aborts when the call sends 50, and also when it sends
// 39. A cancel returns the escrow and leaves the layer empty.
func TestMakeOrderRequiresTheExactCollateral(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders buy escrow is exact", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, sent := range []int64{50, 39} {
		fundLayer(sent)
		mustAbortWith(t, "buy order paid "+math.FormatI64(sent), "exactly", func() {
			MakeOrder(cross(cur), marketId, true, true, 100, 40,
				nowUnix()+3600, true, alice())
		})
	}
	if got := GetUserOrderCount(alice()); got != 0 {
		t.Fatalf("refused calls placed %d orders", got)
	}

	start := layerBalance()
	fundLayer(40)
	hash := MakeOrder(cross(cur), marketId, true, true, 100, 40,
		nowUnix()+3600, true, alice())
	before := coinOf(alice())
	testing.SetOriginSend(chain.NewCoins())
	_, refunded := CancelOrder(cross(cur), hash, alice())
	eqUint(t, "cancel refund", refunded, 40)
	if coinOf(alice())-before != 40 || layerBalance() != start {
		t.Fatalf("cancel paid %d and left %d in the layer", coinOf(alice())-before,
			layerBalance()-start)
	}
}

// TestFillOrderRequiresTheExactPrice refuses an overpayment and an underpayment
// of a fill that buys from a sell order.
func TestFillOrderRequiresTheExactPrice(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders exact fill", 0)
	mintShares(cur, t, marketId, 100, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, 100, 40,
		nowUnix()+3600, true, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	for _, sent := range []int64{25, 19} {
		fundLayer(sent)
		mustAbortWith(t, "fill paid "+math.FormatI64(sent), "exactly", func() {
			FillOrder(cross(cur), hash, 50, bob())
		})
	}
	eqUint(t, "unfilled order", GetOrder(hash).SharesFilled, 0)

	start := layerBalance()
	fundLayer(20)
	_, paid := FillOrder(cross(cur), hash, 50, bob())
	eqUint(t, "collateral paid", paid, 20)
	eqUint(t, "maker proceeds", GetOrder(hash).ClaimableColl, 20)
	if got := layerBalance() - start; got != 20 {
		t.Fatalf("the layer kept %d for a fill of 20", got)
	}
}

// TestRoutedBuyTakesTheBudgetAndRefundsTheRest sends exactly the budget of a
// routed buy. The book fill keeps what it costs, the payer gets back the
// unspent dust, and a call that sends more or less than the budget aborts.
func TestRoutedBuyTakesTheBudgetAndRefundsTheRest(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Combined buy exact budget", 500_000)
	mintShares(cur, t, marketId, 100, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hash := MakeOrder(cross(cur), marketId, true, false, 100, 20,
		nowUnix()+3600, true, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	for _, sent := range []int64{22, 20} {
		fundLayer(sent)
		mustAbortWith(t, "routed buy paid "+math.FormatI64(sent), "exactly", func() {
			FillOrdersThenSwap(cross(cur), marketId, true, true, 21, 0, 0,
				100, bob(), 0)
		})
	}

	start := layerBalance()
	before := coinOf(bob())
	fundLayer(21)
	FillOrdersThenSwap(cross(cur), marketId, true, true, 21, 0, 0, 100,
		carol(), 0)
	eqUint(t, "maker proceeds", GetOrder(hash).ClaimableColl, 20)
	if got := coinOf(bob()) - before; got != 1 {
		t.Fatalf("payer refund: got %d, want 1", got)
	}
	if got := layerBalance() - start; got != 20 {
		t.Fatalf("the layer kept %d for a fill of 20", got)
	}
}

// TestRefusesACoinOtherThanTheCollateral refuses a call that sends another
// coin next to the exact collateral, so that coin is not stranded here.
func TestRefusesACoinOtherThanTheCollateral(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders other coin", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(40)
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 40), chain.NewCoin("uother", 1)))
	mustAbortWith(t, "buy order with another coin", "other than the collateral", func() {
		MakeOrder(cross(cur), marketId, true, true, 100, 40,
			nowUnix()+3600, true, alice())
	})
}

// TestPaidEntryPointsRejectNegativeAmounts checks the int64 boundary that lets
// a MsgCall pass amounts: a negative amount or limit aborts.
func TestPaidEntryPointsRejectNegativeAmounts(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders negative amounts", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(40)
	mustAbortWith(t, "negative order shares", "VALIDATION sharesIn is negative", func() {
		MakeOrder(cross(cur), marketId, true, true, -100, 40, nowUnix()+3600, true, alice())
	})
	mustAbortWith(t, "negative order collateral", "VALIDATION collateralIn is negative", func() {
		MakeOrder(cross(cur), marketId, true, true, 100, -40, nowUnix()+3600, true, alice())
	})
	mustAbortWith(t, "negative fill", "VALIDATION sharesToFill is negative", func() {
		FillOrder(cross(cur), "missing", -1, alice())
	})
	mustAbortWith(t, "negative budget", "VALIDATION amount is negative", func() {
		FillOrdersThenSwap(cross(cur), marketId, true, true, -40, 0, 0, 0, alice(), 0)
	})
	mustAbortWith(t, "negative limit", "VALIDATION limit is negative", func() {
		FillOrdersThenSwap(cross(cur), marketId, true, true, 40, -1, 0, 0, alice(), 0)
	})
	mustAbortWith(t, "negative minimum", "VALIDATION minOut is negative", func() {
		FillOrdersThenSwap(cross(cur), marketId, true, true, 40, 0, 0, -1, alice(), 0)
	})
}

// TestZeroPaymentEntryPointsRejectAttachedCoins checks that an ask, a cancel
// and a claim refuse any attached ugnot instead of stranding it in this realm,
// and that the same calls succeed without coins.
func TestZeroPaymentEntryPointsRejectAttachedCoins(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orders zero payment", 0)
	mintShares(cur, t, marketId, 100, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(7)
	mustAbortWith(t, "ask order with coins", "exactly", func() {
		MakeOrder(cross(cur), marketId, true, false, 100, 40, nowUnix()+3600, true, alice())
	})
	testing.SetOriginSend(chain.NewCoins())
	hash := MakeOrder(cross(cur), marketId, true, false, 100, 40, nowUnix()+3600, true, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(40)
	FillOrder(cross(cur), hash, 100, bob())
	testing.SetOriginSend(chain.NewCoins())

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundLayer(7)
	mustAbortWith(t, "claim with coins", "exactly", func() {
		ClaimProceeds(cross(cur), hash, alice())
	})
	mustAbortWith(t, "cancel with coins", "exactly", func() {
		CancelOrder(cross(cur), hash, alice())
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 7), chain.NewCoin("uother", 1)))
	mustAbortWith(t, "claim with another coin", "other than the collateral", func() {
		ClaimProceeds(cross(cur), hash, alice())
	})
	// The refused calls claimed nothing.
	if GetOrder(hash).ClaimableColl.String() != "40" {
		t.Fatal("a refused call changed the order")
	}
	testing.SetOriginSend(chain.NewCoins())
	_, claimed := ClaimProceeds(cross(cur), hash, alice())
	eqUint(t, "claimed collateral", claimed, 40)
	CancelOrder(cross(cur), hash, alice())
}
