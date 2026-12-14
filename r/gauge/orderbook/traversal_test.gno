package orderbook

import (
	"strconv"
	"strings"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

// priceLadder returns n prices from first upward in steps of step.
func priceLadder(first, step int64, n int) []int64 {
	out := make([]int64, n)
	for i := 0; i < n; i++ {
		out[i] = first + int64(i)*step
	}
	return out
}

// reversedPrices returns the prices in the opposite order.
func reversedPrices(prices []int64) []int64 {
	out := make([]int64, len(prices))
	for i, price := range prices {
		out[len(prices)-1-i] = price
	}
	return out
}

// sameAmounts returns n copies of amount.
func sameAmounts(amount int64, n int) []int64 {
	out := make([]int64, n)
	for i := 0; i < n; i++ {
		out[i] = amount
	}
	return out
}

// bookWithBids places carol's bid for YES shares at each price and returns the
// market. It is a function value for the reason bookWithAsks is one.
var bookWithBids = func(cur realm, t *testing.T, desc string, prices []int64, amounts []int64) string {
	t.Helper()
	marketId := newMarket(cur, t, desc)
	testing.SetRealm(testing.NewUserRealm(carol()))
	for i, price := range prices {
		fundBook(amounts[i])
		CreateBidPool(cross(cur), marketId, amounts[i], true, price, carol())
	}
	return marketId
}

func pricesOf(levels []Level) []int64 {
	out := []int64{}
	for _, level := range levels {
		out = append(out, level.PriceBps)
	}
	return out
}

func samePrices(t *testing.T, label string, got, want []int64) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("%s: %d levels, want %d", label, len(got), len(want))
	}
	for i := range got {
		if got[i] != want[i] {
			t.Fatalf("%s: level %d at %d bps, want %d", label, i, got[i], want[i])
		}
	}
}

func requirePrices(t *testing.T, label string, levels []Level, want []int64) {
	t.Helper()
	samePrices(t, label, pricesOf(levels), want)
}

// TestSweepAsksStopsAfterMaxSweepLevels covers the level bound of a buy: with
// more levels under the ceiling than one sweep walks, the sweep fills the
// MaxSweepLevels cheapest levels, refunds what it did not spend, and leaves the
// deeper levels for the next sweep.
func TestSweepAsksStopsAfterMaxSweepLevels(cur realm, t *testing.T) {
	resetRealm()
	// Twenty levels from 1000 to 2900 bps with 100 shares each, so the level
	// at p costs exactly p / 100.
	prices := priceLadder(1000, 100, MaxSweepLevels+4)
	marketId := bookWithAsks(cur, t, "Bounded ask sweep", reversedPrices(prices),
		sameAmounts(100, len(prices)))
	samePrices(t, "sweep prefix", pricesOf(SweepAskLevels(marketId, false, 9999)),
		prices[:MaxSweepLevels])

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(500)
	sharesOut, used, levels := SweepAsks(cross(cur), marketId, false, 500, 9999,
		0, bob(), bob(), 0)
	if levels != MaxSweepLevels {
		t.Fatalf("levels filled: %d", levels)
	}
	// The sixteen cheapest levels cost 10 + 11 + ... + 25 = 280.
	eqUint(t, "shares bought", sharesOut, 1600)
	eqUint(t, "collateral used", used, 280)
	if coinOf(bob()) != 220 {
		t.Fatalf("refund: %d", coinOf(bob()))
	}
	eqUint(t, "buyer shares", shares.BalanceOf(bob(), sideId(marketId, false)), 1600)
	left := AskPage(marketId, false, 0, 0)
	requirePrices(t, "levels after the sweep", left.Levels, prices[MaxSweepLevels:])
	for _, level := range left.Levels {
		eqUint(t, "deeper level depth", level.Depth, 100)
	}
	checkInvariants(t, marketId)

	// The next sweep starts at the levels that are now the cheapest.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(500)
	sharesOut, used, levels = SweepAsks(cross(cur), marketId, false, 500, 9999,
		0, bob(), bob(), 0)
	if levels != 4 {
		t.Fatalf("levels filled by the second sweep: %d", levels)
	}
	eqUint(t, "second sweep shares", sharesOut, 400)
	eqUint(t, "second sweep collateral", used, 26+27+28+29)
	if price, _ := BestAsk(marketId, false); price != 0 {
		t.Fatalf("best ask after both sweeps: %d", price)
	}
	checkInvariants(t, marketId)
}

func TestZeroPaymentBidsCountTowardSweepLimit(cur realm, t *testing.T) {
	resetRealm()
	prices := priceLadder(5000, 1, MaxSweepLevels)
	market := bookWithBids(cur, t, "Zero payment prefix", prices, sameAmounts(2, len(prices)))
	// None of the better bids can pay for one share. A previous sale at
	// 4000 left a remainder of 6000, so one share can fill there.
	placeBid(cur, t, market, alice(), 2, 4000)
	eqUint(t, "first sale", sellBid(cur, t, market, 4, 4000), 1)
	n, pay := QuoteBidLevel(market, true, 4000, math.I64(1))
	eqUint(t, "shares at deeper bid", n, 1)
	eqUint(t, "payment at deeper bid", pay, 1)

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, market, 1, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	paid, used, levels := SweepBids(cross(cur), market, true, math.I64(1), 4000, uint256.Zero(), bob(), 0)
	if levels != 0 {
		t.Fatalf("filled %d levels beyond the zero-payment prefix", levels)
	}
	eqUint(t, "collateral paid", paid, 0)
	eqUint(t, "shares sold", used, 0)
	eqUint(t, "shares kept", shares.BalanceOf(bob(), market), 1)
	eqUint(t, "untouched bid", BidDepth(market, true, 4000), 1)
	checkInvariants(t, market)
}

// TestSweepBidsStopsAfterMaxSweepLevels covers the level bound of a sell: the
// sweep sells into the MaxSweepLevels highest bid levels, the seller keeps the
// shares they could not take, and the next sweep continues below.
func TestSweepBidsStopsAfterMaxSweepLevels(cur realm, t *testing.T) {
	resetRealm()
	// Twenty bid levels from 5000 to 6900 bps. The level at p holds p / 100,
	// which buys exactly 100 shares.
	prices := priceLadder(5000, 100, MaxSweepLevels+4)
	amounts := make([]int64, len(prices))
	for i, price := range prices {
		amounts[i] = price / 100
	}
	marketId := bookWithBids(cur, t, "Bounded bid sweep", prices, amounts)
	samePrices(t, "sweep prefix", pricesOf(SweepBidLevels(marketId, true, 1)),
		reversedPrices(prices)[:MaxSweepLevels])
	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 2000, bob())

	testing.SetRealm(testing.NewUserRealm(bob()))
	collateralOut, sharesUsed, levels := SweepBids(cross(cur), marketId, true, math.I64(2000),
		1, uint256.Zero(), bob(), 0)
	if levels != MaxSweepLevels {
		t.Fatalf("levels filled: %d", levels)
	}
	// The sixteen highest levels, 6900 down to 5400 bps, pay 69 + 68 + ... + 54.
	eqUint(t, "collateral received", collateralOut, 984)
	eqUint(t, "shares used", sharesUsed, 1600)
	eqUint(t, "seller shares left", shares.BalanceOf(bob(), marketId), 400)
	if coinOf(bob()) != 984 {
		t.Fatalf("seller collateral: %d", coinOf(bob()))
	}
	requirePrices(t, "levels after the sweep", BidPage(marketId, true, 0, 0).Levels,
		[]int64{5300, 5200, 5100, 5000})
	checkInvariants(t, marketId)

	testing.SetRealm(testing.NewUserRealm(bob()))
	collateralOut, sharesUsed, levels = SweepBids(cross(cur), marketId, true, math.I64(400),
		1, uint256.Zero(), bob(), 0)
	if levels != 4 {
		t.Fatalf("levels filled by the second sweep: %d", levels)
	}
	eqUint(t, "second sweep collateral", collateralOut, 53+52+51+50)
	eqUint(t, "second sweep shares", sharesUsed, 400)
	if price, _ := BestBid(marketId, true); price != 0 {
		t.Fatalf("best bid after both sweeps: %d", price)
	}
	checkInvariants(t, marketId)
}

// TestSweepLevelsIncludeTheLimitPrice covers the price limits of both
// directions: a level exactly at the ceiling or the floor is swept, and a level
// one basis point beyond it is not.
func TestSweepLevelsIncludeTheLimitPrice(cur realm, t *testing.T) {
	resetRealm()
	asks := bookWithAsks(cur, t, "Inclusive ceiling", []int64{4501, 4000, 4500},
		[]int64{10, 10, 10})
	requirePrices(t, "ceiling 4500", SweepAskLevels(asks, false, 4500), []int64{4000, 4500})
	requirePrices(t, "ceiling 4499", SweepAskLevels(asks, false, 4499), []int64{4000})
	requirePrices(t, "ceiling 4501", SweepAskLevels(asks, false, 4501), []int64{4000, 4500, 4501})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(20)
	sharesOut, used, levels := SweepAsks(cross(cur), asks, false, 20, 4500, 0, bob(), bob(), 0)
	// Ten shares at 4000 bps cost 4 and ten at 4500 bps cost 5.
	if levels != 2 {
		t.Fatalf("ask levels filled: %d", levels)
	}
	eqUint(t, "shares bought", sharesOut, 20)
	eqUint(t, "collateral used", used, 9)
	eqUint(t, "level above the ceiling", AskDepth(asks, false, 4501), 10)
	checkInvariants(t, asks)

	bids := bookWithBids(cur, t, "Inclusive floor", []int64{3000, 3500, 3499}, []int64{30, 35, 10})
	requirePrices(t, "floor 3500", SweepBidLevels(bids, true, 3500), []int64{3500})
	requirePrices(t, "floor 3501", SweepBidLevels(bids, true, 3501), []int64{})
	requirePrices(t, "floor 3499", SweepBidLevels(bids, true, 3499), []int64{3500, 3499})
	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, bids, 150, bob())

	testing.SetRealm(testing.NewUserRealm(bob()))
	collateralOut, sharesUsed, levels := SweepBids(cross(cur), bids, true, math.I64(150), 3500,
		uint256.Zero(), bob(), 0)
	// The 35 at 3500 bps buys exactly 100 shares.
	if levels != 1 {
		t.Fatalf("bid levels filled: %d", levels)
	}
	eqUint(t, "collateral received", collateralOut, 35)
	eqUint(t, "shares used", sharesUsed, 100)
	eqUint(t, "level below the floor", BidDepth(bids, true, 3499), 10)
	checkInvariants(t, bids)
}

// TestSweepLevelsSkipLimitsOutOfRange covers the limits that skip the book: a
// ceiling or a floor of 0, below 0, or of 10000 bps and more lists no level and
// the sweeps touch nothing, while 9999 and 1 admit every level.
func TestSweepLevelsSkipLimitsOutOfRange(cur realm, t *testing.T) {
	resetRealm()
	asks := bookWithAsks(cur, t, "Ask limits out of range", []int64{1, 9999}, []int64{10, 10})
	bids := bookWithBids(cur, t, "Bid limits out of range", []int64{1, 9999}, []int64{10, 10})
	for _, limit := range []int64{0, -1, Bps, Bps + 1} {
		if n := len(SweepAskLevels(asks, false, limit)); n != 0 {
			t.Fatalf("ceiling %d lists %d ask levels", limit, n)
		}
		if n := len(SweepBidLevels(bids, true, limit)); n != 0 {
			t.Fatalf("floor %d lists %d bid levels", limit, n)
		}
	}
	requirePrices(t, "ceiling 9999", SweepAskLevels(asks, false, 9999), []int64{1, 9999})
	requirePrices(t, "floor 1", SweepBidLevels(bids, true, 1), []int64{9999, 1})

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(10)
	sharesOut, used, levels := SweepAsks(cross(cur), asks, false, 10, Bps, 0, bob(), bob(), 0)
	if !sharesOut.IsZero() || !used.IsZero() || levels != 0 || coinOf(bob()) != 10 {
		t.Fatalf("a ceiling of 10000 bps used the book: %s shares, %s collateral, %d levels",
			sharesOut.String(), used.String(), levels)
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, bids, 10, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	collateralOut, sharesUsed, levels := SweepBids(cross(cur), bids, true, math.I64(10), Bps,
		uint256.Zero(), bob(), 0)
	if !collateralOut.IsZero() || !sharesUsed.IsZero() || levels != 0 {
		t.Fatalf("a floor of 10000 bps used the book: %s collateral, %s shares, %d levels",
			collateralOut.String(), sharesUsed.String(), levels)
	}
	eqUint(t, "lowest ask", AskDepth(asks, false, 1), 10)
	eqUint(t, "highest bid", BidDepth(bids, true, 9999), 10)
	checkInvariants(t, asks)
	checkInvariants(t, bids)
}

// TestAskPageWalksTheBookWithACursor covers the cursor read of asks: pages come
// cheapest first, each page continues after the price of the last one, and the
// pages together list every level once.
func TestAskPageWalksTheBookWithACursor(cur realm, t *testing.T) {
	resetRealm()
	prices := priceLadder(1000, 100, MaxQueryLevels+8)
	marketId := bookWithAsks(cur, t, "Ask pages", reversedPrices(prices),
		sameAmounts(10, len(prices)))

	first := AskPage(marketId, false, 0, 0)
	requirePrices(t, "first page", first.Levels, prices[:MaxQueryLevels])
	if !first.More || first.Next != prices[MaxQueryLevels-1] {
		t.Fatalf("first page continuation: more %v, next %d", first.More, first.Next)
	}
	second := AskPage(marketId, false, first.Next, 0)
	requirePrices(t, "second page", second.Levels, prices[MaxQueryLevels:])
	if second.More || second.Next != 0 {
		t.Fatalf("last page continuation: more %v, next %d", second.More, second.Next)
	}

	walked := []int64{}
	cursor := int64(0)
	for {
		page := AskPage(marketId, false, cursor, 7)
		if len(page.Levels) > 7 {
			t.Fatalf("a page of 7 holds %d levels", len(page.Levels))
		}
		for _, level := range page.Levels {
			eqUint(t, "level depth", level.Depth, 10)
		}
		walked = append(walked, pricesOf(page.Levels)...)
		if !page.More {
			break
		}
		cursor = page.Next
	}
	samePrices(t, "walk in pages of 7", walked, prices)

	if n := len(AskPage(marketId, false, 0, 1000).Levels); n != MaxQueryLevels {
		t.Fatalf("a limit above the maximum read %d levels", n)
	}
	requirePrices(t, "cursor between levels", AskPage(marketId, false, 1050, 2).Levels,
		[]int64{1100, 1200})
	requirePrices(t, "cursor at a level", AskPage(marketId, false, 1100, 2).Levels,
		[]int64{1200, 1300})
	for _, cursor := range []int64{prices[len(prices)-1], 9999, Bps} {
		if page := AskPage(marketId, false, cursor, 0); len(page.Levels) != 0 || page.More {
			t.Fatalf("cursor %d read %d levels", cursor, len(page.Levels))
		}
	}
	if page := AskPage(marketId, true, 0, 0); len(page.Levels) != 0 || page.More {
		t.Fatal("the YES side shows the NO asks")
	}
}

// TestBidPageWalksTheBookWithACursor covers the cursor read of bids: pages come
// at the highest price first and continue below the last price of a page.
func TestBidPageWalksTheBookWithACursor(cur realm, t *testing.T) {
	resetRealm()
	prices := priceLadder(1000, 100, MaxQueryLevels+8)
	marketId := bookWithBids(cur, t, "Bid pages", prices, sameAmounts(10, len(prices)))
	highFirst := reversedPrices(prices)

	first := BidPage(marketId, true, 0, 0)
	requirePrices(t, "first page", first.Levels, highFirst[:MaxQueryLevels])
	if !first.More || first.Next != highFirst[MaxQueryLevels-1] {
		t.Fatalf("first page continuation: more %v, next %d", first.More, first.Next)
	}
	second := BidPage(marketId, true, first.Next, 0)
	requirePrices(t, "second page", second.Levels, highFirst[MaxQueryLevels:])
	if second.More || second.Next != 0 {
		t.Fatalf("last page continuation: more %v, next %d", second.More, second.Next)
	}

	walked := []int64{}
	cursor := int64(0)
	for {
		page := BidPage(marketId, true, cursor, 5)
		for _, level := range page.Levels {
			eqUint(t, "level depth", level.Depth, 10)
		}
		walked = append(walked, pricesOf(page.Levels)...)
		if !page.More {
			break
		}
		cursor = page.Next
	}
	samePrices(t, "walk in pages of 5", walked, highFirst)

	requirePrices(t, "cursor above every level", BidPage(marketId, true, Bps, 1).Levels,
		[]int64{4900})
	requirePrices(t, "cursor between levels", BidPage(marketId, true, 4850, 2).Levels,
		[]int64{4800, 4700})
	requirePrices(t, "cursor at a level", BidPage(marketId, true, 4800, 2).Levels,
		[]int64{4700, 4600})
	for _, cursor := range []int64{1, prices[0]} {
		if page := BidPage(marketId, true, cursor, 0); len(page.Levels) != 0 || page.More {
			t.Fatalf("cursor %d read %d levels", cursor, len(page.Levels))
		}
	}
	price, depth := BestBid(marketId, true)
	if price != 4900 {
		t.Fatalf("best bid: %d", price)
	}
	eqUint(t, "best bid depth", depth, 10)
}

// TestPagesFollowFillsAndWithdrawals covers the live state of the reads: a
// partly filled level shows what is left, an emptied or withdrawn level is gone,
// and the best ask moves to the next level.
func TestPagesFollowFillsAndWithdrawals(cur realm, t *testing.T) {
	resetRealm()
	marketId := bookWithAsks(cur, t, "Live pages", []int64{6000, 3000, 5000, 4000},
		[]int64{10, 10, 10, 10})

	// Five units empty the level at 3000 bps for 3 and buy 5 of the 10 shares
	// at 4000 bps with the other 2.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(5)
	SweepAsks(cross(cur), marketId, false, 5, 9999, 0, bob(), bob(), 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	WithdrawFromPool(cross(cur), marketId, false, 6000, uint256.Zero(), alice())

	page := AskPage(marketId, false, 0, 1)
	requirePrices(t, "first level", page.Levels, []int64{4000})
	eqUint(t, "partly filled depth", page.Levels[0].Depth, 5)
	if !page.More || page.Next != 4000 {
		t.Fatalf("continuation: more %v, next %d", page.More, page.Next)
	}
	page = AskPage(marketId, false, page.Next, 1)
	requirePrices(t, "second level", page.Levels, []int64{5000})
	if page.More {
		t.Fatal("the withdrawn level is still listed")
	}
	price, depth := BestAsk(marketId, false)
	if price != 4000 {
		t.Fatalf("best ask: %d", price)
	}
	eqUint(t, "best ask depth", depth, 5)
	book := GetOrderbook(marketId, false)
	requirePrices(t, "book asks", book.Asks, []int64{4000, 5000})
	if book.MoreAsks || book.BestAskPrice != 4000 {
		t.Fatalf("book: more %v, best %d", book.MoreAsks, book.BestAskPrice)
	}
	checkInvariants(t, marketId)
}

// TestGetOrderbookMarksASideItCuts covers the bound of GetOrderbook: a side of
// exactly MaxQueryLevels levels is complete, and one more level is reported as
// a side that goes deeper rather than dropped silently.
func TestGetOrderbookMarksASideItCuts(cur realm, t *testing.T) {
	resetRealm()
	prices := priceLadder(1000, 100, MaxQueryLevels)
	marketId := bookWithAsks(cur, t, "Book at the bound", prices, sameAmounts(10, len(prices)))
	book := GetOrderbook(marketId, false)
	requirePrices(t, "full side", book.Asks, prices)
	if book.MoreAsks {
		t.Fatal("a side of exactly MaxQueryLevels levels reports more")
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 9000, alice())
	book = GetOrderbook(marketId, false)
	requirePrices(t, "cut side", book.Asks, prices)
	if !book.MoreAsks || book.BestAskPrice != 1000 {
		t.Fatalf("cut side: more %v, best %d", book.MoreAsks, book.BestAskPrice)
	}
	rest := AskPage(marketId, false, book.Asks[len(book.Asks)-1].PriceBps, 0)
	requirePrices(t, "rest of the side", rest.Levels, []int64{9000})

	bidPrices := priceLadder(1000, 100, MaxQueryLevels+1)
	bids := bookWithBids(cur, t, "Bids past the bound", bidPrices, sameAmounts(10, len(bidPrices)))
	bidBook := GetOrderbook(bids, true)
	requirePrices(t, "cut bids", bidBook.Bids, reversedPrices(bidPrices)[:MaxQueryLevels])
	if !bidBook.MoreBids || bidBook.BestBidPrice != bidPrices[len(bidPrices)-1] {
		t.Fatalf("cut bids: more %v, best %d", bidBook.MoreBids, bidBook.BestBidPrice)
	}
	requirePrices(t, "rest of the bids",
		BidPage(bids, true, bidBook.Bids[len(bidBook.Bids)-1].PriceBps, 0).Levels,
		[]int64{1000})
}

// TestRenderSaysWhenASideGoesDeeper covers Render on a side deeper than one
// read: the summary does not count only the levels it shows, and the market
// page lists the leading levels and the cursor that continues them.
func TestRenderSaysWhenASideGoesDeeper(cur realm, t *testing.T) {
	resetRealm()
	prices := priceLadder(1000, 100, MaxQueryLevels+1)
	marketId := bookWithAsks(cur, t, "Rendered deep book", prices, sameAmounts(10, len(prices)))
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(10)
	CreateBidPool(cross(cur), marketId, 10, false, 500, carol())

	shown := strconv.Itoa(MaxQueryLevels)
	summary := Render("")
	if !strings.Contains(summary, "- no asks: more than "+shown+", no bids: 1\n") {
		t.Fatalf("summary of the deep side:\n%s", summary)
	}
	if !strings.Contains(summary, "- yes asks: 0, yes bids: 0\n") {
		t.Fatalf("summary of the empty side:\n%s", summary)
	}

	last := strconv.FormatInt(prices[MaxQueryLevels-1], 10)
	page := Render(marketId)
	if !strings.Contains(page, "- "+last+" bps: 10 shares\n") {
		t.Fatalf("the last level shown is missing:\n%s", page)
	}
	if strings.Contains(page, "- "+strconv.FormatInt(prices[MaxQueryLevels], 10)+" bps:") {
		t.Fatalf("the page lists more than %d levels:\n%s", MaxQueryLevels, page)
	}
	if !strings.Contains(page, "- more ask levels above "+last+" bps: AskPage with cursor "+last+"\n") {
		t.Fatalf("the page does not say where the asks continue:\n%s", page)
	}
	if !strings.Contains(page, "- 500 bps: 10 collateral\n") || strings.Contains(page, "more bid levels") {
		t.Fatalf("the complete bid side:\n%s", page)
	}
}
