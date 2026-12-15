package router

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// askLadder places alice's YES asks of amount shares at each price.
var askLadder = func(cur realm, t *testing.T, marketId string, prices []int64, amount int64) {
	t.Helper()
	for _, price := range prices {
		placeAsk(cur, t, marketId, alice(), amount, price)
	}
}

// bookPrices returns n prices from first upward in steps of step.
func bookPrices(first, step int64, n int) []int64 {
	out := make([]int64, n)
	for i := 0; i < n; i++ {
		out[i] = first + int64(i)*step
	}
	return out
}

// owedDelta returns how much the collateral the book owes for a market grew
// since before.
func owedDelta(marketId string, before *uint256.Uint) *uint256.Uint {
	return math.Sub(orderbook.OwedOf(marketId), before)
}

// TestQuoteBuyWithSweepWalksTheBoundedSweep covers the buy quote on a book
// deeper than one sweep: it quotes the orderbook.MaxSweepLevels cheapest levels,
// as BuyWithSweep fills them, and leaves the rest of the collateral to the
// router venues. After the fill the next quote starts at the deeper levels.
func TestQuoteBuyWithSweepWalksTheBoundedSweep(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote bounded buy sweep", 1_000_000)
	// Twenty levels from 1000 to 2900 bps with 100 shares each: the level at p
	// costs exactly p / 100, and the sixteen cheapest cost 10 + ... + 25 = 280.
	prices := bookPrices(1000, 100, orderbook.MaxSweepLevels+4)
	askLadder(cur, t, marketId, prices, 100)

	quoted, left := QuoteBuyWithSweep(marketId, true, math.I64(500), 9999)
	eqUint(t, "quoted shares", quoted, 1600)
	eqUint(t, "quoted remainder", left, 220)

	owed := orderbook.OwedOf(marketId)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(500)
	total, fromBook, levels, source := BuyWithSweep(cross(cur), marketId, true, 500, 0,
		9999, bob(), 0)
	if !fromBook.Eq(quoted) || levels != orderbook.MaxSweepLevels {
		t.Fatalf("book fill: %s shares from %d levels, quoted %s", fromBook.String(), levels,
			quoted.String())
	}
	if !owedDelta(marketId, owed).Eq(math.Sub(math.I64(500), left)) {
		t.Fatalf("the book took %s, the quote left %s of 500", owedDelta(marketId, owed).String(),
			left.String())
	}
	if source != "mult" || total.Lte(fromBook) {
		t.Fatalf("the remainder did not reach the router: %s total (%s)", total.String(), source)
	}
	for _, price := range prices[orderbook.MaxSweepLevels:] {
		eqUint(t, "deeper level", orderbook.AskDepth(marketId, true, price), 100)
	}

	quoted, left = QuoteBuyWithSweep(marketId, true, math.I64(500), 9999)
	eqUint(t, "next quoted shares", quoted, 400)
	eqUint(t, "next quoted remainder", left, 500-(26+27+28+29))
	owed = orderbook.OwedOf(marketId)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(500)
	_, fromBook, levels, _ = BuyWithSweep(cross(cur), marketId, true, 500, 0, 9999, bob(), 0)
	if !fromBook.Eq(quoted) || levels != 4 {
		t.Fatalf("next book fill: %s shares from %d levels", fromBook.String(), levels)
	}
	if !owedDelta(marketId, owed).Eq(math.Sub(math.I64(500), left)) {
		t.Fatalf("the next fill took %s", owedDelta(marketId, owed).String())
	}
}

// TestQuoteBuyWithSweepRoundsAndStopsAtTheCeiling covers the arithmetic of the
// buy quote against the fill: whole levels cost ceil(depth * price / 10000), a
// level the collateral cannot empty sells floor(rest * 10000 / price) shares,
// and the level at the ceiling is included while the next one is not.
func TestQuoteBuyWithSweepRoundsAndStopsAtTheCeiling(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote buy rounding", 1_000_000)
	placeAsk(cur, t, marketId, alice(), 7, 3333)
	placeAsk(cur, t, marketId, alice(), 13, 6667)
	placeAsk(cur, t, marketId, alice(), 9, 7001)
	placeAsk(cur, t, marketId, alice(), 5, 7002)

	// 7 shares at 3333 cost 3 and 13 at 6667 cost 9. The last 5 units buy 7 of
	// the 9 shares at 7001, which cost exactly 5.
	quoted, left := QuoteBuyWithSweep(marketId, true, math.I64(17), 7001)
	eqUint(t, "quoted shares", quoted, 27)
	eqUint(t, "quoted remainder", left, 0)
	owed := orderbook.OwedOf(marketId)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(17)
	total, fromBook, levels, source := BuyWithSweep(cross(cur), marketId, true, 17, 0,
		7001, bob(), 0)
	if !fromBook.Eq(quoted) || !total.Eq(quoted) || levels != 3 || source != "orderbook" {
		t.Fatalf("fill: %s of %s shares from %d levels (%s)", fromBook.String(), total.String(),
			levels, source)
	}
	eqUint(t, "collateral the book took", owedDelta(marketId, owed), 17)
	eqUint(t, "rest of the ceiling level", orderbook.AskDepth(marketId, true, 7001), 2)

	// The 2 shares left at 7001 cost ceil((14002 - 993) / 10000) = 2, net of the
	// credit the first fill left. The level at 7002 is above the ceiling, so 8
	// units go to the router venues.
	quoted, left = QuoteBuyWithSweep(marketId, true, math.I64(10), 7001)
	eqUint(t, "second quoted shares", quoted, 2)
	eqUint(t, "second quoted remainder", left, 8)
	owed = orderbook.OwedOf(marketId)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(10)
	total, fromBook, levels, source = BuyWithSweep(cross(cur), marketId, true, 10, 0,
		7001, bob(), 0)
	if !fromBook.Eq(quoted) || levels != 1 || source != "mult" || total.Lte(fromBook) {
		t.Fatalf("second fill: %s of %s shares from %d levels (%s)", fromBook.String(),
			total.String(), levels, source)
	}
	eqUint(t, "collateral the book took", owedDelta(marketId, owed), 2)
	eqUint(t, "level above the ceiling", orderbook.AskDepth(marketId, true, 7002), 5)
}

// TestQuoteBuyWithSweepSkipsTheBookOutsideTheRange covers the ceilings that skip
// the book: 0, below 0, and 10000 bps or more. The quote then buys nothing and
// leaves the whole collateral, and BuyWithSweep does not touch the book.
func TestQuoteBuyWithSweepSkipsTheBookOutsideTheRange(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote buy sentinels", 1_000_000)
	placeAsk(cur, t, marketId, alice(), 10, 4000)

	for _, ceiling := range []int64{0, -1, math.BPS, math.BPS + 1} {
		quoted, left := QuoteBuyWithSweep(marketId, true, math.I64(10), ceiling)
		if !quoted.IsZero() || !left.Eq(math.I64(10)) {
			t.Fatalf("ceiling %d quoted %s shares and left %s", ceiling, quoted.String(),
				left.String())
		}
		testing.SetRealm(testing.NewUserRealm(bob()))
		fundRouter(10)
		total, fromBook, levels, source := BuyWithSweep(cross(cur), marketId, true, 10, 0,
			ceiling, bob(), 0)
		if !fromBook.IsZero() || levels != 0 || source == "orderbook" || total.IsZero() {
			t.Fatalf("ceiling %d: %s shares from the book, %d levels (%s)", ceiling,
				fromBook.String(), levels, source)
		}
	}
	eqUint(t, "untouched level", orderbook.AskDepth(marketId, true, 4000), 10)
	// 9999 bps is a valid ceiling and reaches the level.
	quoted, _ := QuoteBuyWithSweep(marketId, true, math.I64(10), 9999)
	eqUint(t, "quote at 9999", quoted, 10)
}

// TestQuoteSellWithSweepWalksTheBoundedSweep covers the sell quote on a bid
// side deeper than one sweep: it quotes the orderbook.MaxSweepLevels highest
// levels, as SellWithSweep fills them, and leaves the other shares to the AMM.
func TestQuoteSellWithSweepWalksTheBoundedSweep(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote bounded sell sweep", 1_000_000)
	// Twenty bid levels from 5000 to 6900 bps. The level at p holds p / 100,
	// which buys exactly 100 shares; the sixteen highest pay 69 + ... + 54 = 984.
	prices := bookPrices(5000, 100, orderbook.MaxSweepLevels+4)
	for _, price := range prices {
		placeBid(cur, t, marketId, carol(), price/100, price)
	}
	splitFor(cur, bob(), marketId, 2_400)

	quoted, left := QuoteSellWithSweep(marketId, true, math.I64(2_000), 1)
	eqUint(t, "quoted collateral", quoted, 984)
	eqUint(t, "quoted remainder", left, 400)

	owed := orderbook.OwedOf(marketId)
	held := shares.BalanceOf(bookAddr(), marketId)
	testing.SetRealm(testing.NewUserRealm(bob()))
	total, fromBook, levels, source := SellWithSweep(cross(cur), marketId, true,
		2_000, 0, 1, bob(), 0)
	if !fromBook.Eq(quoted) || levels != orderbook.MaxSweepLevels {
		t.Fatalf("book fill: %s collateral from %d levels, quoted %s", fromBook.String(), levels,
			quoted.String())
	}
	if !math.Sub(owed, orderbook.OwedOf(marketId)).Eq(quoted) {
		t.Fatalf("the bids paid %s", math.Sub(owed, orderbook.OwedOf(marketId)).String())
	}
	eqUint(t, "shares the bids took", math.Sub(shares.BalanceOf(bookAddr(), marketId), held), 1600)
	if source != "mult" || total.Lte(fromBook) {
		t.Fatalf("the remainder did not reach the AMM: %s total (%s)", total.String(), source)
	}
	for _, price := range prices[:4] {
		eqUint(t, "deeper level", orderbook.BidDepth(marketId, true, price), price/100)
	}

	quoted, left = QuoteSellWithSweep(marketId, true, math.I64(400), 1)
	eqUint(t, "next quoted collateral", quoted, 53+52+51+50)
	eqUint(t, "next quoted remainder", left, 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	total, fromBook, levels, source = SellWithSweep(cross(cur), marketId, true,
		400, 0, 1, bob(), 0)
	if !fromBook.Eq(quoted) || !total.Eq(quoted) || levels != 4 || source != "orderbook" {
		t.Fatalf("next fill: %s of %s collateral from %d levels (%s)", fromBook.String(),
			total.String(), levels, source)
	}
}

// TestQuoteSellWithSweepRoundsAndStopsAtTheFloor covers the arithmetic of the
// sell quote against the fill: each level pays its cumulative invoice,
// floor((shares * price + unpaid) / 10000), and carries the unpaid fraction, so
// a level is empty at the first share whose invoice reaches its depth. The
// level at the floor is included while the next one down is not.
func TestQuoteSellWithSweepRoundsAndStopsAtTheFloor(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote sell rounding", 1_000_000)
	placeBid(cur, t, marketId, carol(), 13, 6667)
	placeBid(cur, t, marketId, carol(), 7, 3333)
	placeBid(cur, t, marketId, carol(), 10, 3332)
	splitFor(cur, bob(), marketId, 100)

	// The 13 at 6667 is empty after ceil(130000 / 6667) = 20 shares, which pay
	// floor(13.334) = 13, while 19 shares would pay only floor(12.6673) = 12.
	// The other 10 shares get floor(3.333) = 3 of the 7 at 3333, which carries
	// 3330 ten-thousandths unpaid.
	quoted, left := QuoteSellWithSweep(marketId, true, math.I64(30), 3333)
	eqUint(t, "quoted collateral", quoted, 16)
	eqUint(t, "quoted remainder", left, 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	total, fromBook, levels, source := SellWithSweep(cross(cur), marketId, true,
		30, 0, 3333, bob(), 0)
	if !fromBook.Eq(quoted) || !total.Eq(quoted) || levels != 2 || source != "orderbook" {
		t.Fatalf("fill: %s of %s collateral from %d levels (%s)", fromBook.String(),
			total.String(), levels, source)
	}
	eqUint(t, "rest of the floor level", orderbook.BidDepth(marketId, true, 3333), 4)

	// The 4 left at 3333 are empty after ceil((40000 - 3330) / 3333) = 12
	// shares, which pay floor((39996 + 3330) / 10000) = 4. The level at 3332 is
	// below the floor, so 8 shares go to the AMM.
	quoted, left = QuoteSellWithSweep(marketId, true, math.I64(20), 3333)
	eqUint(t, "second quoted collateral", quoted, 4)
	eqUint(t, "second quoted remainder", left, 8)
	held := shares.BalanceOf(bookAddr(), marketId)
	testing.SetRealm(testing.NewUserRealm(bob()))
	total, fromBook, levels, source = SellWithSweep(cross(cur), marketId, true,
		20, 0, 3333, bob(), 0)
	if !fromBook.Eq(quoted) || levels != 1 || source != "mult" || total.Lte(fromBook) {
		t.Fatalf("second fill: %s of %s collateral from %d levels (%s)", fromBook.String(),
			total.String(), levels, source)
	}
	eqUint(t, "shares the floor level took", math.Sub(shares.BalanceOf(bookAddr(), marketId), held), 12)
	eqUint(t, "level below the floor", orderbook.BidDepth(marketId, true, 3332), 10)
}

// TestQuoteSellWithSweepSkipsTheBookOutsideTheRange covers the floors that skip
// the book: 0, below 0, and 10000 bps or more. The quote then sells nothing and
// leaves every share, and SellWithSweep does not touch the book.
func TestQuoteSellWithSweepSkipsTheBookOutsideTheRange(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote sell sentinels", 1_000_000)
	placeBid(cur, t, marketId, carol(), 30, 3000)
	splitFor(cur, bob(), marketId, 400)

	for _, floor := range []int64{0, -1, math.BPS, math.BPS + 1} {
		quoted, left := QuoteSellWithSweep(marketId, true, math.I64(50), floor)
		if !quoted.IsZero() || !left.Eq(math.I64(50)) {
			t.Fatalf("floor %d quoted %s collateral and left %s", floor, quoted.String(),
				left.String())
		}
		testing.SetRealm(testing.NewUserRealm(bob()))
		total, fromBook, levels, source := SellWithSweep(cross(cur), marketId, true,
			50, 0, floor, bob(), 0)
		if !fromBook.IsZero() || levels != 0 || source == "orderbook" || total.IsZero() {
			t.Fatalf("floor %d: %s collateral from the book, %d levels (%s)", floor,
				fromBook.String(), levels, source)
		}
	}
	eqUint(t, "untouched level", orderbook.BidDepth(marketId, true, 3000), 30)
	// 1 bps is a valid floor and reaches the level.
	quoted, _ := QuoteSellWithSweep(marketId, true, math.I64(50), 1)
	eqUint(t, "quote at 1 bps", quoted, 15)
}
