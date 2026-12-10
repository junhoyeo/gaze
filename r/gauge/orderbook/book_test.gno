package orderbook

import (
	"strings"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
)

// TestPoolIdsAreDistinct covers the id derivation: the side, the price, and the
// kind of pool all separate the spaces.
func TestPoolIdsAreDistinct(t *testing.T) {
	marketA := "a1"
	marketB := "b2"
	askYes := AskPoolId(marketA, true, 5000)
	askNo := AskPoolId(marketA, false, 5000)
	askElsewhere := AskPoolId(marketA, true, 6000)
	askOtherMarket := AskPoolId(marketB, true, 5000)
	bidYes := BidPoolId(marketA, true, 5000)

	if askYes == askNo || askYes == askElsewhere || askYes == askOtherMarket || askYes == bidYes {
		t.Fatal("pool ids collide")
	}
	if AskPoolId(marketA, true, 5000) != askYes {
		t.Fatal("the same parameters must give the same id")
	}
	if BidPoolId(marketA, true, 5000) != bidYes {
		t.Fatal("the same bid parameters must give the same id")
	}
}

// TestOrderbookSortsLevels covers the view: asks arrive cheapest first, bids
// arrive at the highest price first, and both sides stay separate.
func TestOrderbookSortsLevels(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook view sorting")

	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, price := range []int64{5000, 3000, 4000} {
		fundBook(10)
		MintAndPool(cross(cur), marketId, math.I64(10), true, price, alice())
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	for _, price := range []int64{2000, 4500, 3000} {
		fundBook(10)
		CreateBidPool(cross(cur), marketId, math.I64(10), true, price, bob())
	}

	no := GetOrderbook(marketId, false)
	if len(no.Asks) != 3 {
		t.Fatalf("ask levels: %d", len(no.Asks))
	}
	wantAsks := []int64{3000, 4000, 5000}
	for i, want := range wantAsks {
		if no.Asks[i].PriceBps != want {
			t.Fatalf("ask %d: %d, want %d", i, no.Asks[i].PriceBps, want)
		}
		eqUint(t, "ask depth", no.Asks[i].Depth, 10)
	}
	if no.BestAskPrice != 3000 {
		t.Fatalf("best ask: %d", no.BestAskPrice)
	}
	eqUint(t, "best ask depth", no.BestAskDepth, 10)
	if len(no.Bids) != 0 {
		t.Fatalf("the NO book shows %d bids", len(no.Bids))
	}

	yes := GetOrderbook(marketId, true)
	if len(yes.Bids) != 3 {
		t.Fatalf("bid levels: %d", len(yes.Bids))
	}
	wantBids := []int64{4500, 3000, 2000}
	for i, want := range wantBids {
		if yes.Bids[i].PriceBps != want {
			t.Fatalf("bid %d: %d, want %d", i, yes.Bids[i].PriceBps, want)
		}
	}
	if yes.BestBidPrice != 4500 {
		t.Fatalf("best bid: %d", yes.BestBidPrice)
	}
	eqUint(t, "best bid depth", yes.BestBidDepth, 10)
	if len(yes.Asks) != 0 {
		t.Fatalf("the YES book shows %d asks", len(yes.Asks))
	}
	checkInvariants(t, marketId)
}

// TestZeroedLevelsLeaveTheBook covers the index: a level that is filled or
// cancelled disappears from the views.
func TestZeroedLevelsLeaveTheBook(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook zeroed levels")

	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, price := range []int64{3000, 4000, 5000} {
		fundBook(10)
		MintAndPool(cross(cur), marketId, math.I64(10), true, price, alice())
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(4)
	FillAsk(cross(cur), marketId, false, 4000, math.I64(10), uint256.Zero(), bob(), 0)

	book := GetOrderbook(marketId, false)
	if len(book.Asks) != 2 {
		t.Fatalf("ask levels after the fill: %d", len(book.Asks))
	}
	if book.Asks[0].PriceBps != 3000 || book.Asks[1].PriceBps != 5000 {
		t.Fatalf("ask order after the fill: %d, %d", book.Asks[0].PriceBps,
			book.Asks[1].PriceBps)
	}
	if !AskDepth(marketId, false, 4000).IsZero() {
		t.Fatal("the filled level still reports depth")
	}

	// Cancelling the last provider of the top level removes it as well.
	testing.SetRealm(testing.NewUserRealm(alice()))
	WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), alice())
	book = GetOrderbook(marketId, false)
	if len(book.Asks) != 1 || book.Asks[0].PriceBps != 3000 {
		t.Fatalf("ask levels after the cancel: %d", len(book.Asks))
	}
	checkInvariants(t, marketId)
}

// TestDepthQueries covers the fixed price list queries of the source contract.
func TestDepthQueries(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook depth queries")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, math.I64(10), true, 4000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(7)
	CreateBidPool(cross(cur), marketId, math.I64(7), true, 6000, bob())

	prices := []int64{4000, 5000, 6000}
	asks, _ := DepthsAt(marketId, false, prices)
	eqUint(t, "ask at 4000", asks[0], 10)
	eqUint(t, "ask at 5000", asks[1], 0)
	eqUint(t, "ask at 6000", asks[2], 0)

	_, bids := DepthsAt(marketId, true, prices)
	eqUint(t, "bid at 4000", bids[0], 0)
	eqUint(t, "bid at 5000", bids[1], 0)
	eqUint(t, "bid at 6000", bids[2], 7)

	// The single price helpers agree with the lists.
	eqUint(t, "ask depth helper", AskDepth(marketId, false, 4000), 10)
	eqUint(t, "bid depth helper", BidDepth(marketId, true, 6000), 7)
	checkInvariants(t, marketId)
}

// TestSpreadView covers the best bid and best ask of one side together.
func TestSpreadView(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook spread view")

	bidPrice, bidDepth, askPrice, askDepth := GetSpread(marketId, true)
	if bidPrice != 0 || askPrice != 0 || !bidDepth.IsZero() || !askDepth.IsZero() {
		t.Fatal("an empty book reported a spread")
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(20)
	MintAndPool(cross(cur), marketId, math.I64(20), false, 4200, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(30)
	CreateBidPool(cross(cur), marketId, math.I64(30), true, 3800, bob())

	bidPrice, bidDepth, askPrice, askDepth = GetSpread(marketId, true)
	if bidPrice != 3800 {
		t.Fatalf("best bid: %d", bidPrice)
	}
	eqUint(t, "bid depth", bidDepth, 30)
	if askPrice != 4200 {
		t.Fatalf("best ask: %d", askPrice)
	}
	eqUint(t, "ask depth", askDepth, 20)
	checkInvariants(t, marketId)
}

// TestUserPositionView covers the position views of both pool kinds.
func TestUserPositionView(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook position views")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, math.I64(10), true, 5000, alice())

	scaled, withdrawable, pending, debt := AskPositionOf(marketId, false, 5000, alice())
	eqUint(t, "ask scaled", scaled, 10)
	eqUint(t, "ask withdrawable", withdrawable, 10)
	eqUint(t, "ask pending", pending, 0)
	eqUint(t, "ask debt", debt, 0)

	// A stranger has an empty position.
	scaled, _, _, _ = AskPositionOf(marketId, false, 5000, dave())
	eqUint(t, "stranger scaled", scaled, 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 20, bob())

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(20)
	CreateBidPool(cross(cur), marketId, math.I64(20), true, 4000, carol())

	testing.SetRealm(testing.NewUserRealm(bob()))
	SellToBid(cross(cur), marketId, true, 4000, math.I64(20), uint256.Zero(), bob(), 0)

	scaled, withdrawable, pending, debt = BidPositionOf(marketId, true, 4000, carol())
	eqUint(t, "bid scaled", scaled, 20)
	eqUint(t, "bid withdrawable", withdrawable, 12)
	eqUint(t, "bid pending", pending, 20)
	eqUint(t, "bid debt", debt, 0)
	checkInvariants(t, marketId)
}

// TestRenderShowsTheBook covers the render entry point that the node serves.
func TestRenderShowsTheBook(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook render")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, math.I64(10), true, 4000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(5)
	CreateBidPool(cross(cur), marketId, math.I64(5), true, 4500, bob())

	summary := Render("")
	if !strings.Contains(summary, "# Gauge orderbook") {
		t.Fatal("summary header missing")
	}
	if !strings.Contains(summary, marketId) {
		t.Fatal("summary does not list the market")
	}
	detail := Render(marketId)
	if !strings.Contains(detail, "4000 bps") {
		t.Fatal("ask level missing from the render")
	}
	if !strings.Contains(detail, "4500 bps") {
		t.Fatal("bid level missing from the render")
	}
	if !strings.Contains(detail, "collateral owed: 5") {
		t.Fatal("the owed line is missing")
	}
}
