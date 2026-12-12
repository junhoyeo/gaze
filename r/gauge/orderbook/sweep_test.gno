package orderbook

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

// askLevels places n shares on sale at each price, funded by alice, and returns
// the market. The caller keeps the YES side, so every level offers NO shares.
// It is a function value: runtime.AssertOriginCall counts named call frames,
// and a closure of this realm adds none.
var bookWithAsks = func(cur realm, t *testing.T, desc string, prices []int64, amounts []int64) string {
	t.Helper()
	marketId := newMarket(cur, t, desc)
	testing.SetRealm(testing.NewUserRealm(alice()))
	for i, price := range prices {
		fundBook(amounts[i])
		MintAndPool(cross(cur), marketId, math.I64(amounts[i]), true, price, alice())
	}
	return marketId
}

// TestSweepAsksWalksLevels covers a sweep that fills two levels and refunds the
// collateral it did not need.
func TestSweepAsksWalksLevels(cur realm, t *testing.T) {
	resetRealm()
	marketId := bookWithAsks(cur, t, "Orderbook sweep asks", []int64{4000, 5000}, []int64{10, 10})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(10)
	sharesOut, used, levels := SweepAsks(cross(cur), marketId, false, math.I64(10), 5000,
		uint256.Zero(), bob(), bob(), 0)
	eqUint(t, "shares bought", sharesOut, 20)
	eqUint(t, "collateral used", used, 9)
	if levels != 2 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "bob no shares", shares.BalanceOf(bob(), sideId(marketId, false)), 20)
	if coinOf(bob()) != 1 {
		t.Fatalf("refund: %d", coinOf(bob()))
	}
	eqUint(t, "cheap level", AskDepth(marketId, false, 4000), 0)
	eqUint(t, "dear level", AskDepth(marketId, false, 5000), 0)
	checkInvariants(t, marketId)
}

// TestSweepAsksRespectsCeiling covers the price ceiling: a level above it is not
// touched and the collateral for it comes back.
func TestSweepAsksRespectsCeiling(cur realm, t *testing.T) {
	resetRealm()
	marketId := bookWithAsks(cur, t, "Orderbook sweep ceiling", []int64{4000, 6000}, []int64{10, 10})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(10)
	sharesOut, used, levels := SweepAsks(cross(cur), marketId, false, math.I64(10), 4500,
		uint256.Zero(), bob(), bob(), 0)
	eqUint(t, "shares bought", sharesOut, 10)
	eqUint(t, "collateral used", used, 4)
	if levels != 1 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "refunded", uint256.NewUint(uint64(coinOf(bob()))), 6)
	eqUint(t, "level above the ceiling", AskDepth(marketId, false, 6000), 10)
	checkInvariants(t, marketId)
}

// TestSweepAsksWithoutCeiling covers a call that asks for no pool liquidity: the
// whole amount is returned and no level is touched.
func TestSweepAsksWithoutCeiling(cur realm, t *testing.T) {
	resetRealm()
	marketId := bookWithAsks(cur, t, "Orderbook sweep disabled", []int64{4000}, []int64{10})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(10)
	sharesOut, used, levels := SweepAsks(cross(cur), marketId, false, math.I64(10), 0,
		uint256.Zero(), bob(), bob(), 0)
	eqUint(t, "shares bought", sharesOut, 0)
	eqUint(t, "collateral used", used, 0)
	if levels != 0 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "refunded", uint256.NewUint(uint64(coinOf(bob()))), 10)
	eqUint(t, "level depth", AskDepth(marketId, false, 4000), 10)
	checkInvariants(t, marketId)
}

// TestSweepAsksPartialLastLevel covers a fill that takes only a part of the last
// level it reaches.
func TestSweepAsksPartialLastLevel(cur realm, t *testing.T) {
	resetRealm()
	marketId := bookWithAsks(cur, t, "Orderbook sweep partial", []int64{5000}, []int64{10})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(3)
	sharesOut, used, levels := SweepAsks(cross(cur), marketId, false, math.I64(3), 5000,
		uint256.Zero(), bob(), bob(), 0)
	eqUint(t, "shares bought", sharesOut, 6)
	eqUint(t, "collateral used", used, 3)
	if levels != 1 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "remaining depth", AskDepth(marketId, false, 5000), 4)
	checkInvariants(t, marketId)
}

// TestSweepAsksTakesTheCheapestLevelFirst covers the order of the sweep when the
// levels are created out of order.
func TestSweepAsksTakesTheCheapestLevelFirst(cur realm, t *testing.T) {
	resetRealm()
	marketId := bookWithAsks(cur, t, "Orderbook sweep cheapest first",
		[]int64{5000, 4000, 3000}, []int64{10, 10, 10})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(7)
	sharesOut, used, levels := SweepAsks(cross(cur), marketId, false, math.I64(7), 5000,
		uint256.Zero(), bob(), bob(), 0)
	eqUint(t, "shares bought", sharesOut, 20)
	eqUint(t, "collateral used", used, 7)
	if levels != 2 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "cheapest level", AskDepth(marketId, false, 3000), 0)
	eqUint(t, "middle level", AskDepth(marketId, false, 4000), 0)
	eqUint(t, "dearest level", AskDepth(marketId, false, 5000), 10)
	checkInvariants(t, marketId)
}

// TestSweepAsksRefundsAnotherAddress covers a refund that goes somewhere other
// than the buyer, which is how the router recovers the unspent envelope.
func TestSweepAsksRefundsAnotherAddress(cur realm, t *testing.T) {
	resetRealm()
	marketId := bookWithAsks(cur, t, "Orderbook sweep refund", []int64{4000}, []int64{10})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(6)
	_, used, _ := SweepAsks(cross(cur), marketId, false, math.I64(6), 4000,
		uint256.Zero(), bob(), dave(), 0)
	eqUint(t, "collateral used", used, 4)
	if coinOf(dave()) != 2 {
		t.Fatalf("third party refund: %d", coinOf(dave()))
	}
	checkInvariants(t, marketId)
}

// TestSweepBidsWalksLevels covers a sell that walks two bid levels from the
// highest price down.
func TestSweepBidsWalksLevels(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook sweep bids")

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 400, bob())

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, math.I64(100), true, 5000, carol())

	testing.SetRealm(testing.NewUserRealm(dave()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, math.I64(100), true, 4000, dave())

	testing.SetRealm(testing.NewUserRealm(bob()))
	collateralOut, sharesUsed, levels := SweepBids(cross(cur), marketId, true, math.I64(300),
		3000, uint256.Zero(), bob(), 0)
	eqUint(t, "collateral received", collateralOut, 140)
	eqUint(t, "shares used", sharesUsed, 300)
	if levels != 2 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "best level", BidDepth(marketId, true, 5000), 0)
	eqUint(t, "second level", BidDepth(marketId, true, 4000), 60)
	eqUint(t, "seller shares left", shares.BalanceOf(bob(), marketId), 100)
	checkInvariants(t, marketId)
}

// TestSweepBidsRespectsFloor covers the price floor: a level below it is not
// touched and the shares for it stay with the seller.
func TestSweepBidsRespectsFloor(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook sweep floor")

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 400, bob())

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, math.I64(100), true, 5000, carol())

	testing.SetRealm(testing.NewUserRealm(dave()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, math.I64(100), true, 3000, dave())

	testing.SetRealm(testing.NewUserRealm(bob()))
	collateralOut, sharesUsed, levels := SweepBids(cross(cur), marketId, true, math.I64(300),
		4000, uint256.Zero(), bob(), 0)
	eqUint(t, "collateral received", collateralOut, 100)
	eqUint(t, "shares used", sharesUsed, 200)
	if levels != 1 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "floor level untouched", BidDepth(marketId, true, 3000), 100)
	eqUint(t, "seller shares left", shares.BalanceOf(bob(), marketId), 200)
	checkInvariants(t, marketId)
}

// TestSweepBidsTakesTheHighestPriceFirst covers the order of the bid sweep when
// the levels are created out of order.
func TestSweepBidsTakesTheHighestPriceFirst(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook sweep bids highest first")

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 400, bob())

	testing.SetRealm(testing.NewUserRealm(dave()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, math.I64(100), true, 3000, dave())

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, math.I64(100), true, 5000, carol())

	testing.SetRealm(testing.NewUserRealm(bob()))
	collateralOut, _, levels := SweepBids(cross(cur), marketId, true, math.I64(200), 3000,
		uint256.Zero(), bob(), 0)
	eqUint(t, "collateral received", collateralOut, 100)
	if levels != 1 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "highest level emptied", BidDepth(marketId, true, 5000), 0)
	eqUint(t, "lower level untouched", BidDepth(marketId, true, 3000), 100)
	checkInvariants(t, marketId)
}

// TestSweepBidsWithoutFloor covers a call that asks for no bid liquidity: no
// level is touched and the seller keeps the whole position.
func TestSweepBidsWithoutFloor(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook sweep bids disabled")

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 100, bob())

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, math.I64(100), true, 5000, carol())

	testing.SetRealm(testing.NewUserRealm(bob()))
	collateralOut, sharesUsed, levels := SweepBids(cross(cur), marketId, true, math.I64(100),
		0, uint256.Zero(), bob(), 0)
	eqUint(t, "collateral received", collateralOut, 0)
	eqUint(t, "shares used", sharesUsed, 0)
	if levels != 0 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "level depth", BidDepth(marketId, true, 5000), 100)
	eqUint(t, "seller shares", shares.BalanceOf(bob(), marketId), 100)
	checkInvariants(t, marketId)
}

// TestSweepGuards covers the slippage guards of both sweep directions. The
// aborted calls run on their own market because revive cannot roll back the
// mutations made before the panic.
func TestSweepGuards(cur realm, t *testing.T) {
	resetRealm()
	marketId := bookWithAsks(cur, t, "Orderbook sweep guards", []int64{5000}, []int64{10})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(1)
	mustAbort(t, "ask sweep below the minimum shares", func() {
		SweepAsks(cross(cur), marketId, false, math.I64(1), 5000, math.I64(100),
			bob(), bob(), 0)
	})

	bidMarket := newMarket(cur, t, "Orderbook sweep guard bids")
	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, bidMarket, 10, bob())
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(10)
	CreateBidPool(cross(cur), bidMarket, math.I64(10), true, 5000, carol())

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "bid sweep below the minimum collateral", func() {
		SweepBids(cross(cur), bidMarket, true, math.I64(2), 5000, math.I64(100), bob(), 0)
	})
}
