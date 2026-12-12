package router

import (
	"chain"
	"chain/banker"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/orderbook"
	"gno.land/r/gauge/shares"
)

func bookAddr() address {
	return chain.PackageAddress("gno.land/r/gauge/orderbook")
}

// fundBook credits the orderbook with the collateral of a message.
func fundBook(amount int64) {
	coins := chain.NewCoins(chain.NewCoin("ugnot", amount))
	testing.IssueCoins(bookAddr(), coins)
	testing.SetOriginSend(coins)
}

func carol() address {
	return address("g1carol0000000000000000000000000000000000")
}

func bookBalance() int64 {
	return banker.NewReadonlyBanker().GetCoin(bookAddr(), "ugnot")
}

// placeAsk creates an ask level that sells YES shares at priceBps. The caller
// keeps the NO side, so a buyer of YES fills this level.
var placeAsk = func(cur realm, t *testing.T, marketId string, who address, amount int64, priceBps int64) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	fundBook(amount)
	orderbook.MintAndPool(cross(cur), marketId, math.I64(amount), false, priceBps, who)
}

// placeBid creates a bid level for YES shares.
var placeBid = func(cur realm, t *testing.T, marketId string, who address, amount int64, priceBps int64) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	fundBook(amount)
	orderbook.CreateBidPool(cross(cur), marketId, math.I64(amount), true, priceBps, who)
}

// TestBuyWithSweepTakesTheBookFirst covers the venue order of a buy: the book
// fills at its price level and the rest of the envelope goes through the router.
func TestBuyWithSweepTakesTheBookFirst(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep buy book first", 1_000_000)
	placeAsk(cur, t, marketId, alice(), 10, 4000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(10)
	total, fromBook, levels, source := BuyWithSweep(cross(cur), marketId, true, math.I64(10),
		uint256.Zero(), 5000, bob(), 0)
	if fromBook.String() != "10" {
		t.Fatalf("shares from the book: %s", fromBook.String())
	}
	if levels != 1 {
		t.Fatalf("levels touched: %d", levels)
	}
	if source != "mult" {
		t.Fatalf("source: %s", source)
	}
	if total.Lte(fromBook) {
		t.Fatalf("the rest of the order did not reach the router: %s", total.String())
	}
	if !shares.BalanceOf(bob(), marketId).Eq(total) {
		t.Fatal("the buyer did not receive every share")
	}
	// The book level is gone and its collateral is owed to the provider.
	if !orderbook.AskDepth(marketId, true, 4000).IsZero() {
		t.Fatalf("level depth: %s", orderbook.AskDepth(marketId, true, 4000).String())
	}
	if !orderbook.OwedOf(marketId).Eq(math.I64(4)) {
		t.Fatalf("book owes: %s", orderbook.OwedOf(marketId).String())
	}
	// The router spends the whole envelope, so nothing stays behind.
	if routerBalance() != 0 {
		t.Fatalf("router retained %d", routerBalance())
	}
}

// TestBuyWithSweepRespectsCeiling covers the price ceiling of the book leg.
func TestBuyWithSweepRespectsCeiling(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep buy ceiling", 1_000_000)
	placeAsk(cur, t, marketId, alice(), 10, 4000)
	placeAsk(cur, t, marketId, bob(), 10, 6000)

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundRouter(10)
	_, fromBook, levels, _ := BuyWithSweep(cross(cur), marketId, true, math.I64(10),
		uint256.Zero(), 4500, carol(), 0)
	if fromBook.String() != "10" {
		t.Fatalf("shares from the book: %s", fromBook.String())
	}
	if levels != 1 {
		t.Fatalf("levels touched: %d", levels)
	}
	// The level above the ceiling keeps its inventory.
	if orderbook.AskDepth(marketId, true, 6000).String() != "10" {
		t.Fatalf("level above the ceiling: %s", orderbook.AskDepth(marketId, true, 6000).String())
	}
}

// TestBuyWithSweepSkipsTheBook covers a ceiling of zero, which sends the whole
// order to the router venues.
func TestBuyWithSweepSkipsTheBook(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep buy skip", 1_000_000)
	placeAsk(cur, t, marketId, alice(), 10, 4000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(10)
	total, fromBook, levels, source := BuyWithSweep(cross(cur), marketId, true, math.I64(10),
		uint256.Zero(), 0, bob(), 0)
	if !fromBook.IsZero() || levels != 0 {
		t.Fatalf("the book was used with a zero ceiling: %s, %d", fromBook.String(), levels)
	}
	if source == "orderbook" {
		t.Fatal("the source reports the book")
	}
	if total.IsZero() {
		t.Fatal("no shares bought")
	}
	if orderbook.AskDepth(marketId, true, 4000).String() != "10" {
		t.Fatal("the untouched level changed")
	}
}

// TestBuyWithSweepMinOut covers the slippage guard across both venues.
func TestBuyWithSweepMinOut(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep buy min out", 1_000_000)
	placeAsk(cur, t, marketId, alice(), 10, 4000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(10)
	mustAbort(t, "minimum output above the fill", func() {
		BuyWithSweep(cross(cur), marketId, true, math.I64(10), math.I64(1_000_000),
			5000, bob(), 0)
	})
}

// TestSellWithSweepTakesTheBidsFirst covers the venue order of a sell: the book
// pays its price and the rest of the position goes through the router.
func TestSellWithSweepTakesTheBidsFirst(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep sell bids first", 1_000_000)
	placeBid(cur, t, marketId, alice(), 30, 3000)

	// Bob buys a position that he can sell.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100), uint256.Zero(), bob())
	if bought.IsZero() {
		t.Fatal("no position bought")
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	total, fromBook, levels, source := SellWithSweep(cross(cur), marketId, true, math.I64(50),
		uint256.Zero(), 2500, bob(), 0)
	if fromBook.String() != "15" {
		t.Fatalf("collateral from the book: %s", fromBook.String())
	}
	if levels != 1 {
		t.Fatalf("levels touched: %d", levels)
	}
	if source != "orderbook" {
		t.Fatalf("source: %s", source)
	}
	if !total.Eq(fromBook) {
		t.Fatalf("the order used another venue: %s", total.String())
	}
	if !orderbook.BidDepth(marketId, true, 3000).Eq(math.I64(15)) {
		t.Fatalf("bid level depth: %s", orderbook.BidDepth(marketId, true, 3000).String())
	}
}

// TestSellWithSweepFloorSkipsTheBid covers a floor above the only bid level.
func TestSellWithSweepFloorSkipsTheBid(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep sell floor", 1_000_000)
	placeBid(cur, t, marketId, alice(), 30, 3000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100), uint256.Zero(), bob())
	_ = bought

	testing.SetRealm(testing.NewUserRealm(bob()))
	total, fromBook, levels, source := SellWithSweep(cross(cur), marketId, true, math.I64(50),
		uint256.Zero(), 3500, bob(), 0)
	if !fromBook.IsZero() || levels != 0 {
		t.Fatalf("the book was used below the floor: %s, %d", fromBook.String(), levels)
	}
	if source == "orderbook" {
		t.Fatal("the source reports the book")
	}
	if total.IsZero() {
		t.Fatal("the sale paid nothing")
	}
	if orderbook.BidDepth(marketId, true, 3000).String() != "30" {
		t.Fatal("the untouched bid level changed")
	}
}

// TestSellWithSweepMixedSources covers a position that the book fills only in
// part, with the remainder sold through the router.
func TestSellWithSweepMixedSources(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep sell mixed", 1_000_000)
	placeBid(cur, t, marketId, alice(), 10, 3000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(200)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(200), uint256.Zero(), bob())
	if bought.Lt(math.I64(60)) {
		t.Fatalf("position too small: %s", bought.String())
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	total, fromBook, levels, source := SellWithSweep(cross(cur), marketId, true, math.I64(60),
		uint256.Zero(), 2500, bob(), 0)
	if fromBook.String() != "10" {
		t.Fatalf("collateral from the book: %s", fromBook.String())
	}
	if levels != 1 {
		t.Fatalf("levels touched: %d", levels)
	}
	if source != "mult" {
		t.Fatalf("source: %s", source)
	}
	if total.Lte(fromBook) {
		t.Fatalf("the remainder did not reach the router: %s", total.String())
	}
}

// TestSellWithSweepMinOut covers the slippage guard of a sell.
func TestSellWithSweepMinOut(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep sell min out", 1_000_000)
	placeBid(cur, t, marketId, alice(), 10, 3000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(200)
	Buy(cross(cur), marketId, true, math.I64(200), uint256.Zero(), bob())

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "minimum collateral above the fill", func() {
		SellWithSweep(cross(cur), marketId, true, math.I64(20), math.I64(1_000_000),
			2500, bob(), 0)
	})
}

// TestSweepBookSettlesProviders covers the full round trip: a provider places a
// level, the router routes an order through it, and the provider collects the
// collateral afterwards.
func TestSweepBookSettlesProviders(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep book settlement", 1_000_000)
	placeAsk(cur, t, marketId, alice(), 20, 4500)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(9)
	_, fromBook, _, _ := BuyWithSweep(cross(cur), marketId, true, math.I64(9), uint256.Zero(),
		4500, bob(), 0)
	if !fromBook.Eq(math.I64(20)) {
		t.Fatalf("shares from the book: %s", fromBook.String())
	}

	// The provider collects the nine units the buyer paid.
	testing.SetRealm(testing.NewUserRealm(alice()))
	claimed := orderbook.ClaimProceeds(cross(cur), marketId, true, 4500, alice())
	if !claimed.Eq(math.I64(9)) {
		t.Fatalf("provider claimed: %s", claimed.String())
	}
	if bookBalance() != 0 {
		t.Fatalf("the book retained %d", bookBalance())
	}
}

// TestBuyWithSweepDeadline covers the deadline guard before any venue runs.
func TestBuyWithSweepDeadline(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sweep deadline", 1_000_000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(10)
	mustAbort(t, "expired sweep", func() {
		BuyWithSweep(cross(cur), marketId, true, math.I64(10), uint256.Zero(), 5000, bob(),
			nowUnix()-1)
	})
}
