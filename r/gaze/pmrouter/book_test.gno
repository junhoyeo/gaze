package pmrouter

import (
	"chain"
	"fmt"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func keyOf(sharesIn, collateralIn int64, isBuy bool, index int) string {
	return priceKey(&Order{Shares: math.I64(sharesIn), Collateral: math.I64(collateralIn),
		IsBuy: isBuy, Index: index})
}

// requireBookOrder checks that orders lists exactly the wanted order ids.
func requireBookOrder(t *testing.T, label string, orders []Order, want ...string) {
	t.Helper()
	if len(orders) != len(want) {
		t.Fatalf("%s: %d orders, want %d", label, len(orders), len(want))
	}
	for i, o := range orders {
		if o.Hash != want[i] {
			t.Fatalf("%s: order %d is %s, want %s", label, i, o.Hash, want[i])
		}
	}
}

// mustPanicWith checks that a call that stays in this realm panics with a
// message that contains want. revive only reports aborts that cross a realm.
func mustPanicWith(t *testing.T, label, want string, fn func()) {
	t.Helper()
	defer func() {
		r := recover()
		if r == nil {
			t.Fatalf("%s: expected a panic", label)
		}
		if msg := fmt.Sprintf("%v", r); !strings.Contains(msg, want) {
			t.Fatalf("%s: panicked with %q, want %q", label, msg, want)
		}
	}()
	fn()
}

func requireQuote(t *testing.T, label string, q BookQuote, shares, collateral, left int64,
	fills, expired, scanned int, stop string) {
	t.Helper()
	eqUint(t, label+" shares", q.Shares, shares)
	eqUint(t, label+" collateral", q.Collateral, collateral)
	eqUint(t, label+" left", q.Left, left)
	if q.Fills != fills || q.Expired != expired || q.Scanned != scanned || q.Stop != stop {
		t.Fatalf("%s: fills %d expired %d scanned %d stop %s, want %d %d %d %s", label,
			q.Fills, q.Expired, q.Scanned, q.Stop, fills, expired, scanned, stop)
	}
}

// TestPriceKeyIsExact checks the book key on prices that differ by less than
// one part in 2^120, on equal prices written with different amounts, and on
// the extreme int64 amounts.
func TestPriceKeyIsExact(t *testing.T) {
	const top = int64(1<<63 - 1)
	// Ascending prices as (shares, collateral).
	prices := [][2]int64{
		{top, 1},
		{3, 1},
		{1_000_000_000, 333_333_334},
		{1 << 62, 1<<62 - 1},
		{1<<62 + 1, 1 << 62},
		{top - 1, top - 2},
		{top, top - 1},
		{1, 1},
		{1, top},
	}
	for i := 1; i < len(prices); i++ {
		lo, hi := prices[i-1], prices[i]
		if keyOf(lo[0], lo[1], false, 9) >= keyOf(hi[0], hi[1], false, 0) {
			t.Fatalf("ask %d does not sort after ask %d", i, i-1)
		}
		if keyOf(lo[0], lo[1], true, 0) <= keyOf(hi[0], hi[1], true, 9) {
			t.Fatalf("bid %d does not sort before bid %d", i, i-1)
		}
	}
	// Equal prices share the price part, and the position breaks the tie.
	for _, isBuy := range []bool{false, true} {
		early, late := keyOf(6, 2, isBuy, 1), keyOf(3, 1, isBuy, 5)
		if early[:48] != late[:48] || early >= late {
			t.Fatalf("equal prices: %s and %s", early, late)
		}
		if keyOf(1<<62, 1<<61, isBuy, 0)[:48] != keyOf(2, 1, isBuy, 0)[:48] {
			t.Fatal("equal large prices have different keys")
		}
	}
}

// TestBookOrderIsPriceThenTime places orders out of price order on both
// directions and both sides. The views list them by exact price and then by
// placement, and a route fills them in that order, ending in a partial fill
// whose payment is the cumulative one of FillOrder.
func TestBookOrderIsPriceThenTime(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Book price time order", 0)
	mintShares(cur, t, marketId, 1_703, alice())
	mintShares(cur, t, marketId, 1_300, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	ask := func(size, cost int64) string {
		return MakeOrder(cross(cur), marketId, true, false, size, cost, nowUnix()+3600, true, alice())
	}
	a1 := ask(100, 50)
	a2 := ask(300, 100)
	a3 := ask(200, 100)
	a4 := ask(1_000, 334)
	a5 := ask(3, 1)
	noAsk := MakeOrder(cross(cur), marketId, false, false, 100, 10, nowUnix()+3600, true, alice())

	testing.SetRealm(testing.NewUserRealm(carol()))
	bid := func(size, payment int64) string {
		fundLayer(payment)
		return MakeOrder(cross(cur), marketId, true, true, size, payment, nowUnix()+3600, true, carol())
	}
	b1 := bid(100, 20)
	b2 := bid(100, 30)
	b3 := bid(200, 60)
	b4 := bid(1_000, 201)

	requireBookOrder(t, "asks", GetActiveOrders(marketId, true, false, 10), a2, a5, a4, a1, a3)
	requireBookOrder(t, "bids", GetActiveOrders(marketId, true, true, 10), b2, b3, b4, b1)
	requireBookOrder(t, "no asks", GetActiveOrders(marketId, false, false, 10), noAsk)
	requireBookOrder(t, "no bids", GetActiveOrders(marketId, false, true, 10))

	// 100 buys a2, 1 buys a5, and 100 covers 299 shares of a4: the cumulative
	// price of 299 shares at 334 per 1,000 rounds up to 100.
	requireQuote(t, "buy quote", QuoteOrderFills(marketId, true, true, 201, 0, 0),
		602, 201, 0, 3, 0, 3, StopAmount)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(201)
	total, fromBook := FillOrdersThenSwap(cross(cur), marketId, true, true, 201, 0, 0, 0, bob(), 0)
	eqUint(t, "bought", total, 602)
	eqUint(t, "bought from book", fromBook, 602)
	eqUint(t, "a4 paid", GetOrder(a4).CollateralFilled, 100)
	requireBookOrder(t, "asks after the buy", GetActiveOrders(marketId, true, false, 10), a4, a1, a3)
	// The rest of a4 costs what is left of its total.
	fundLayer(234)
	_, paid := FillOrder(cross(cur), a4, 0, bob())
	eqUint(t, "rest of a4", paid, 234)

	// 300 shares fill b2 and b3, and 100 more shares get floor(100 * 201 / 1,000).
	requireQuote(t, "sale quote", QuoteOrderFills(marketId, true, false, 400, 0, 0),
		400, 110, 0, 3, 0, 3, StopAmount)
	before := coinOf(bob())
	total, fromBook = FillOrdersThenSwap(cross(cur), marketId, true, false, 400, 0, 0, 0, bob(), 0)
	eqUint(t, "sale proceeds", total, 110)
	eqUint(t, "sold to book", fromBook, 400)
	if coinOf(bob())-before != 110 {
		t.Fatalf("seller received %d", coinOf(bob())-before)
	}
	// The last fill of b4 takes the rest of its escrow.
	_, received := FillOrder(cross(cur), b4, 0, bob())
	eqUint(t, "rest of b4", received, 181)
	requireBookOrder(t, "bids after the sale", GetActiveOrders(marketId, true, true, 10), b1)
	eqUint(t, "no ask untouched", GetOrder(noAsk).SharesFilled, 0)
	eqUint(t, "a1 untouched", GetOrder(a1).SharesFilled, 0)
}

// TestRoutePriceAndFillLimits covers the ceiling of a buy, the floor of a sale,
// prices between two basis points, the fill limit, and the argument checks.
func TestRoutePriceAndFillLimits(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Route price limits", 500_000)
	mintShares(cur, t, marketId, 20_300, alice())
	mintShares(cur, t, marketId, 250, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	ask := func(size, cost int64) string {
		return MakeOrder(cross(cur), marketId, true, false, size, cost, nowUnix()+3600, true, alice())
	}
	x1 := ask(100, 40)
	x2 := ask(20_000, 10_001) // 5000.5 bps
	x3 := ask(100, 50)
	x4 := ask(100, 60)
	bid := func(size, payment int64) string {
		fundLayer(payment)
		return MakeOrder(cross(cur), marketId, true, true, size, payment, nowUnix()+3600, true, alice())
	}
	y1 := bid(100, 40)
	y2 := bid(100, 50)
	y3 := bid(20_000, 9_999) // 4999.5 bps
	y4 := bid(100, 60)

	// A ceiling of 5000 admits 0.5 itself but not 0.50005.
	requireQuote(t, "ceiling", QuoteOrderFills(marketId, true, true, 100, 0, 5_000),
		200, 90, 10, 2, 0, 3, StopPrice)
	// One more basis point admits x2, and 10 buys 19 of its shares.
	requireQuote(t, "higher ceiling", QuoteOrderFills(marketId, true, true, 100, 0, 5_001),
		219, 100, 0, 3, 0, 3, StopAmount)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(100)
	total, fromBook := FillOrdersThenSwap(cross(cur), marketId, true, true, 100, 0, 5_000, 0, bob(), 0)
	eqUint(t, "book part", fromBook, 200)
	if total.Lte(fromBook) {
		t.Fatal("the rest of the budget did not reach the AMM")
	}
	eqUint(t, "x1 filled", GetOrder(x1).SharesFilled, 100)
	eqUint(t, "x3 filled", GetOrder(x3).SharesFilled, 100)
	eqUint(t, "x2 above the ceiling", GetOrder(x2).SharesFilled, 0)
	eqUint(t, "x4 above the ceiling", GetOrder(x4).SharesFilled, 0)

	// A floor of 5000 admits 0.6 and 0.5 but not 0.49995.
	requireQuote(t, "floor", QuoteOrderFills(marketId, true, false, 250, 0, 5_000),
		200, 110, 50, 2, 0, 3, StopPrice)
	total, fromBook = FillOrdersThenSwap(cross(cur), marketId, true, false, 250, 0, 5_000, 0, bob(), 0)
	eqUint(t, "sold to book", fromBook, 200)
	if total.Lte(math.I64(110)) {
		t.Fatal("the rest of the shares did not reach the AMM")
	}
	eqUint(t, "y3 below the floor", GetOrder(y3).SharesFilled, 0)
	eqUint(t, "y1 below the floor", GetOrder(y1).SharesFilled, 0)
	eqUint(t, "y2 filled", GetOrder(y2).SharesFilled, 100)
	eqUint(t, "y4 filled", GetOrder(y4).SharesFilled, 100)

	// The fill limit stops the walk with budget left.
	requireQuote(t, "fill limit", QuoteOrderFills(marketId, true, true, 10_100, 1, 0),
		20_000, 10_001, 99, 1, 0, 1, StopLimit)
	requireQuote(t, "whole book", QuoteOrderFills(marketId, true, true, 10_100, 0, 0),
		20_100, 10_061, 39, 2, 0, 2, StopEnd)

	mustPanicWith(t, "negative price limit", "VALIDATION limitPriceBps is negative", func() {
		QuoteOrderFills(marketId, true, true, 100, 0, -1)
	})
	mustPanicWith(t, "fill limit above the maximum", "VALIDATION limit is above MaxRouteFills", func() {
		QuoteOrderFills(marketId, true, true, 100, MaxRouteFills+1, 0)
	})
	fundLayer(100)
	mustAbortWith(t, "route above the maximum", "VALIDATION limit is above MaxRouteFills", func() {
		FillOrdersThenSwap(cross(cur), marketId, true, true, 100, MaxRouteFills+1, 0, 0, bob(), 0)
	})
	mustAbortWith(t, "route with a negative price limit", "VALIDATION limitPriceBps is negative", func() {
		FillOrdersThenSwap(cross(cur), marketId, true, true, 100, 0, -1, 0, bob(), 0)
	})
}

// TestRouteScanCapAndPages fills a book with MaxRouteScan orders that are too
// large for the buyer ahead of an order the buyer could fill. The route visits
// MaxRouteScan entries, says so in the quote, and buys from the AMM, while the
// paged view and a direct fill still reach the order behind them.
func TestRouteScanCapAndPages(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Route scan cap", 500_000)
	mintShares(cur, t, marketId, MaxRouteScan*1_000+100, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	for i := 0; i < MaxRouteScan; i++ {
		MakeOrder(cross(cur), marketId, true, false, 1_000, 400, nowUnix()+3600, false, alice())
	}
	behind := MakeOrder(cross(cur), marketId, true, false, 100, 45, nowUnix()+3600, true, alice())

	requireQuote(t, "scan cap", QuoteOrderFills(marketId, true, true, 100, 0, 0),
		0, 0, 100, 0, 0, MaxRouteScan, StopScan)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(100)
	total, fromBook := FillOrdersThenSwap(cross(cur), marketId, true, true, 100, 0, 0, 0, bob(), 0)
	eqUint(t, "book part", fromBook, 0)
	if total.IsZero() {
		t.Fatal("the AMM bought nothing")
	}
	eqUint(t, "order behind the cap", GetOrder(behind).SharesFilled, 0)

	// Pages stop at MaxViewOrders and continue with the cursor.
	if got := len(GetActiveOrders(marketId, true, false, 1_000)); got != MaxViewOrders {
		t.Fatalf("first page: %d", got)
	}
	page, next := GetActiveOrdersPage(marketId, true, false, "", 1_000)
	if len(page) != MaxViewOrders || next == "" {
		t.Fatalf("first page: %d orders, cursor %q", len(page), next)
	}
	page, next = GetActiveOrdersPage(marketId, true, false, next, 1_000)
	requireBookOrder(t, "second page", page, behind)
	if next != "" {
		t.Fatalf("cursor after the last page: %q", next)
	}
	if got := len(GetMarketOrderHashes(marketId, 0, 1_000)); got != MaxViewOrders {
		t.Fatalf("history page: %d", got)
	}
	tail := GetMarketOrderHashes(marketId, MaxRouteScan, 10)
	if len(tail) != 1 || tail[0] != behind {
		t.Fatalf("history page at the last offset: %d", len(tail))
	}

	// A direct fill reaches the order behind the cap.
	fundLayer(45)
	_, paid := FillOrder(cross(cur), behind, 0, bob())
	eqUint(t, "direct fill", paid, 45)
}

// TestFillAndCancelUnlistOrders checks the live index on every way an order
// leaves it except expiry: a partial fill keeps its place, and a full fill or
// a cancel removes it, on each side and direction.
func TestFillAndCancelUnlistOrders(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Live index removal", 0)
	mintShares(cur, t, marketId, 300, alice())
	mintShares(cur, t, marketId, 300, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	partial := MakeOrder(cross(cur), marketId, true, false, 100, 50, nowUnix()+3600, true, alice())
	whole := MakeOrder(cross(cur), marketId, true, false, 100, 50, nowUnix()+3600, false, alice())
	noAsk := MakeOrder(cross(cur), marketId, false, false, 100, 50, nowUnix()+3600, true, alice())
	fundLayer(30)
	yesBid := MakeOrder(cross(cur), marketId, true, true, 100, 30, nowUnix()+3600, true, alice())
	fundLayer(30)
	noBid := MakeOrder(cross(cur), marketId, false, true, 100, 30, nowUnix()+3600, true, alice())
	counts := func() string {
		return math.FormatI64(int64(GetListedOrderCount(marketId, true, false))) + "," +
			math.FormatI64(int64(GetListedOrderCount(marketId, false, false))) + "," +
			math.FormatI64(int64(GetListedOrderCount(marketId, true, true))) + "," +
			math.FormatI64(int64(GetListedOrderCount(marketId, false, true)))
	}
	if counts() != "2,1,1,1" {
		t.Fatalf("listed: %s", counts())
	}
	if GetOrder(noBid).Index != 4 {
		t.Fatalf("index: %d", GetOrder(noBid).Index)
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(20)
	FillOrder(cross(cur), partial, 40, bob())
	requireBookOrder(t, "after a partial fill", GetActiveOrders(marketId, true, false, 10), partial, whole)
	fundLayer(50)
	FillOrder(cross(cur), whole, 0, bob())
	FillOrder(cross(cur), yesBid, 0, bob())
	if counts() != "1,1,0,1" {
		t.Fatalf("listed after the full fills: %s", counts())
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
	for _, hash := range []string{partial, noAsk, noBid} {
		testing.SetOriginSend(chain.NewCoins())
		CancelOrder(cross(cur), hash, alice())
	}
	if counts() != "0,0,0,0" {
		t.Fatalf("listed after the cancels: %s", counts())
	}
	// A second cancel finds nothing to refund, and the fill proceeds stay
	// claimable.
	testing.SetOriginSend(chain.NewCoins())
	refundedShares, refundedCollateral := CancelOrder(cross(cur), partial, alice())
	eqUint(t, "second refund", refundedShares, 0)
	eqUint(t, "second refund collateral", refundedCollateral, 0)
	testing.SetOriginSend(chain.NewCoins())
	_, claimed := ClaimProceeds(cross(cur), partial, alice())
	eqUint(t, "proceeds after the cancel", claimed, 20)
	eqUint(t, "alice yes after the refund", shares.BalanceOf(alice(), marketId), 160)
}

// TestExpiredOrdersLeaveTheIndex covers expiry on both directions: views skip
// expired orders, a route removes the ones it meets, PruneExpiredOrders
// removes the rest in bounded steps, and the makers still withdraw.
func TestExpiredOrdersLeaveTheIndex(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Expired orders", 0)
	mintShares(cur, t, marketId, 600, alice())
	mintShares(cur, t, marketId, 100, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	ask := func(cost, life int64) string {
		return MakeOrder(cross(cur), marketId, true, false, 100, cost, nowUnix()+life, true, alice())
	}
	e1 := ask(40, 10)
	e2 := ask(41, 10)
	live1 := ask(45, 3600)
	e3 := ask(46, 10)
	live2 := ask(50, 3600)
	e4 := ask(55, 10)
	fundLayer(30)
	expiredBid := MakeOrder(cross(cur), marketId, true, true, 100, 30, nowUnix()+10, true, alice())
	fundLayer(25)
	liveBid := MakeOrder(cross(cur), marketId, true, true, 100, 25, nowUnix()+3600, true, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundLayer(21)
	FillOrder(cross(cur), e2, 50, bob())

	testing.SkipHeights(3)
	requireBookOrder(t, "live asks", GetActiveOrders(marketId, true, false, 10), live1, live2)
	_, asks := GetOrderbook(marketId, true, 10)
	if len(asks) != 2 || asks[0].PriceBps != 4_500 || asks[1].PriceBps != 5_000 {
		t.Fatalf("ask levels: %d", len(asks))
	}
	if got := GetListedOrderCount(marketId, true, false); got != 6 {
		t.Fatalf("listed before the route: %d", got)
	}

	// The buy meets e1 and e2 before live1 and removes them.
	requireQuote(t, "buy past expired asks", QuoteOrderFills(marketId, true, true, 45, 0, 0),
		100, 45, 0, 1, 2, 3, StopAmount)
	fundLayer(45)
	FillOrdersThenSwap(cross(cur), marketId, true, true, 45, 0, 0, 0, bob(), 0)
	if got := GetListedOrderCount(marketId, true, false); got != 3 {
		t.Fatalf("listed after the route: %d", got)
	}
	requireQuote(t, "sale past an expired bid", QuoteOrderFills(marketId, true, false, 100, 0, 0),
		100, 25, 0, 1, 1, 2, StopAmount)
	FillOrdersThenSwap(cross(cur), marketId, true, false, 100, 0, 0, 0, bob(), 0)
	if got := GetListedOrderCount(marketId, true, true); got != 0 {
		t.Fatalf("listed bids after the sale: %d", got)
	}

	// Pruning walks the rest in steps: e3 and live2, then e4 after the cursor.
	removed, next := PruneExpiredOrders(cross(cur), marketId, true, false, "", 2)
	if removed != 1 || next == "" {
		t.Fatalf("first prune: %d, cursor %q", removed, next)
	}
	removed, next = PruneExpiredOrders(cross(cur), marketId, true, false, next, 1)
	if removed != 1 || next != "" {
		t.Fatalf("second prune: %d, cursor %q", removed, next)
	}
	requireBookOrder(t, "listed asks", GetActiveOrders(marketId, true, false, 10), live2)
	if got := GetListedOrderCount(marketId, true, false); got != 1 {
		t.Fatalf("listed after pruning: %d", got)
	}
	if removed, next := PruneExpiredOrders(cross(cur), marketId, false, false, "", 0); removed != 0 || next != "" {
		t.Fatal("pruned an empty book")
	}
	mustAbortWith(t, "prune limit", "VALIDATION limit must be between 0 and MaxPruneScan", func() {
		PruneExpiredOrders(cross(cur), marketId, true, false, "", MaxPruneScan+1)
	})

	// Expired orders keep their escrow and proceeds for the maker.
	testing.SetRealm(testing.NewUserRealm(alice()))
	testing.SetOriginSend(chain.NewCoins())
	_, claimed := ClaimProceeds(cross(cur), e2, alice())
	eqUint(t, "proceeds of the expired order", claimed, 21)
	before := shares.BalanceOf(alice(), marketId)
	for _, hash := range []string{e1, e2, e3, e4} {
		testing.SetOriginSend(chain.NewCoins())
		CancelOrder(cross(cur), hash, alice())
	}
	eqUint(t, "refunded shares", math.Sub(shares.BalanceOf(alice(), marketId), before), 350)
	testing.SetOriginSend(chain.NewCoins())
	_, refunded := CancelOrder(cross(cur), expiredBid, alice())
	eqUint(t, "refunded collateral", refunded, 30)
	eqUint(t, "live bid filled", GetOrder(liveBid).SharesFilled, 100)
}

// TestLargeHistoryKeepsTheBookSmall places many orders and removes all but one.
// The history views still page through every order, while routes and views
// visit only the listed order.
func TestLargeHistoryKeepsTheBookSmall(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Large order history", 0)
	const n = 60
	mintShares(cur, t, marketId, n*10, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	hashes := []string{}
	for i := 0; i < n; i++ {
		hashes = append(hashes, MakeOrder(cross(cur), marketId, true, false, 10, int64(1+i%7),
			nowUnix()+3600, true, alice()))
	}
	for _, hash := range hashes[:n-1] {
		testing.SetOriginSend(chain.NewCoins())
		CancelOrder(cross(cur), hash, alice())
	}
	last := hashes[n-1]

	if GetMarketOrderCount(marketId) != n || GetListedOrderCount(marketId, true, false) != 1 {
		t.Fatalf("counts: %d history, %d listed", GetMarketOrderCount(marketId),
			GetListedOrderCount(marketId, true, false))
	}
	requireQuote(t, "route over a long history", QuoteOrderFills(marketId, true, true, 4, 0, 0),
		10, 4, 0, 1, 0, 1, StopAmount)
	requireBookOrder(t, "active orders", GetActiveOrders(marketId, true, false, 0), last)
	page := GetMarketOrderHashes(marketId, n-5, 10)
	if len(page) != 5 || page[0] != hashes[n-5] || page[4] != last {
		t.Fatalf("history page: %d", len(page))
	}
	if len(GetUserOrderHashes(alice(), n-2, 10)) != 2 || len(GetMarketOrderHashes(marketId, n, 10)) != 0 {
		t.Fatal("history page at the end")
	}
}

// TestLegacyViewsReadTheIndex covers the depth of GetOrderbook, levels that
// round several exact prices to one basis point, and a price beyond the int64
// range of basis points.
func TestLegacyViewsReadTheIndex(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Legacy order views", 0)
	mintShares(cur, t, marketId, 30_005, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	ask := func(size, cost int64) string {
		return MakeOrder(cross(cur), marketId, true, false, size, cost, nowUnix()+3600, true, alice())
	}
	ask(10_000, 3_334)
	ask(3, 1)          // 3333.33 bps
	ask(10_000, 3_333) // 3333 bps, the same level
	ask(10_000, 3_340)
	huge := ask(1, 1_000_000_000_000_000)      // 10^19 bps
	huger := ask(1, 1_000_000_000_000_000_000) // 10^22 bps, beyond 64 bits
	fundLayer(200)
	MakeOrder(cross(cur), marketId, true, true, 1_000, 200, nowUnix()+3600, true, alice())

	bids, asks := GetOrderbook(marketId, true, 2)
	if len(bids) != 1 || bids[0].PriceBps != 2_000 {
		t.Fatalf("bid levels: %d", len(bids))
	}
	if len(asks) != 1 || asks[0].PriceBps != 3_333 || asks[0].Count != 2 {
		t.Fatalf("best two asks: %d levels", len(asks))
	}
	eqUint(t, "level depth", asks[0].Shares, 10_003)
	_, asks = GetOrderbook(marketId, true, 0)
	if len(asks) != 4 || asks[1].PriceBps != 3_334 || asks[3].PriceBps != maxPriceBps || asks[3].Count != 2 {
		t.Fatalf("all asks: %d levels", len(asks))
	}
	if !strings.Contains(Render(marketId), math.FormatI64(maxPriceBps)+" bps") {
		t.Fatal("render does not show the capped price")
	}
	requireBookOrder(t, "active orders", GetActiveOrders(marketId, true, false, 0)[4:], huge, huger)
}
