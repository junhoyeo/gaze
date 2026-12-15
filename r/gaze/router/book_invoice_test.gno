package router

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook"
)

// buyMatchesQuote quotes a buy of YES from the book and runs it through
// BuyWithSweep. The book must sell the quoted shares for the collateral that
// the quote does not leave for the other venues. It returns the quote.
var buyMatchesQuote = func(cur realm, t *testing.T, market string, who address,
	collateral, ceiling int64) (*uint256.Uint, *uint256.Uint) {
	t.Helper()
	quoted, left := QuoteBuyWithSweep(market, true, math.I64(collateral), ceiling)
	owed := orderbook.OwedOf(market)
	testing.SetRealm(testing.NewUserRealm(who))
	fundRouter(collateral)
	_, fromBook, _, _ := BuyWithSweep(cross(cur), market, true, collateral, 0, ceiling, who, 0)
	spent := math.Sub(orderbook.OwedOf(market), owed)
	if !fromBook.Eq(quoted) || !math.Add(spent, left).Eq(math.I64(collateral)) {
		t.Fatalf("quoted %s shares leaving %s, the book sold %s for %s", quoted.String(),
			left.String(), fromBook.String(), spent.String())
	}
	return quoted, left
}

// sellMatchesQuote quotes a sale of YES to the book and runs it through
// SellWithSweep. The book must pay the quoted collateral for the shares that
// the quote does not leave for the other venues. It returns the quote.
var sellMatchesQuote = func(cur realm, t *testing.T, market string, who address,
	sharesIn, floor int64) (*uint256.Uint, *uint256.Uint) {
	t.Helper()
	quoted, left := QuoteSellWithSweep(market, true, math.I64(sharesIn), floor)
	held := orderbook.RecomputeSharesOwed(market, true)
	testing.SetRealm(testing.NewUserRealm(who))
	_, fromBook, _, _ := SellWithSweep(cross(cur), market, true, sharesIn, 0, floor, who, 0)
	taken := math.Sub(orderbook.RecomputeSharesOwed(market, true), held)
	if !fromBook.Eq(quoted) || !math.Add(taken, left).Eq(math.I64(sharesIn)) {
		t.Fatalf("quoted %s collateral leaving %s shares, the book paid %s for %s", quoted.String(),
			left.String(), fromBook.String(), taken.String())
	}
	return quoted, left
}

// An ask of five shares at 4000 bps invoices ceil(5 * 0.4) = 2 per cycle. A
// direct fill of one share pays 1, so the other four cost the second coin. In
// the next cycle a sweep of 1 buys two shares, and a sweep of 2 takes the last
// three for 1 and leaves 1 for the other venues.
func TestBuyQuoteFollowsTheAskInvoice(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Book quote ask invoice", 1_000_000)
	placeAsk(cur, t, market, alice(), 5, 4000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(1)
	orderbook.FillAsk(cross(cur), market, true, 4000, 1, 1, bob(), 0)

	// A ceiling of zero or of the full price scale skips the book.
	for _, ceiling := range []int64{0, math.BPS} {
		got, left := QuoteBuyWithSweep(market, true, math.I64(1), ceiling)
		eqUint(t, "shares without the book", got, 0)
		eqUint(t, "collateral without the book", left, 1)
	}
	got, left := buyMatchesQuote(cur, t, market, carol(), 1, 4000)
	eqUint(t, "shares after the direct fill", got, 4)
	eqUint(t, "collateral left after the direct fill", left, 0)

	placeAsk(cur, t, market, alice(), 5, 4000)
	got, _ = buyMatchesQuote(cur, t, market, carol(), 1, 4000)
	eqUint(t, "first sweep of the new cycle", got, 2)
	got, left = buyMatchesQuote(cur, t, market, carol(), 2, 4000)
	eqUint(t, "shares after the sweep", got, 3)
	eqUint(t, "collateral left after the sweep", left, 1)
	_, _, earned := orderbook.AskInfo(market, true, 4000)
	eqUint(t, "two cycle invoices", earned, 4)
}

// A bid of 3 at 4000 bps pays floor(shares * 0.4) per cycle. A direct sale of
// four shares pays 1, and one more share completes the second coin although
// one share alone is worth 0.4. The last coin then pays for three shares, and
// the rest of the order goes to the other venues.
func TestSellQuoteFollowsTheBidInvoice(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Book quote bid invoice", 1_000_000)
	placeBid(cur, t, market, alice(), 3, 4000)
	splitFor(cur, bob(), market, 200)
	testing.SetRealm(testing.NewUserRealm(bob()))
	_, paid := orderbook.SellToBid(cross(cur), market, true, 4000, 4, 1, bob(), 0)
	eqUint(t, "direct sale of four shares", paid, 1)

	// A floor of zero or of the full price scale skips the book.
	for _, floor := range []int64{0, math.BPS} {
		got, left := QuoteSellWithSweep(market, true, math.I64(1), floor)
		eqUint(t, "collateral without the book", got, 0)
		eqUint(t, "shares without the book", left, 1)
	}
	got, left := sellMatchesQuote(cur, t, market, bob(), 1, 4000)
	eqUint(t, "one share after the direct sale", got, 1)
	eqUint(t, "shares left after the direct sale", left, 0)
	got, left = sellMatchesQuote(cur, t, market, bob(), 103, 4000)
	eqUint(t, "last coin after the sweep", got, 1)
	eqUint(t, "shares left after the sweep", left, 100)
	eqUint(t, "emptied level", orderbook.BidDepth(market, true, 4000), 0)
}

// A lot that rounds to nothing is passed over by the quotes and the sweeps
// alike. One share is worth nothing to a fresh bid at 4000 bps and 1 to a bid
// at 3000 bps that carries 0.8 unpaid. An ask whose last share the rounding of
// its first fill already paid for sells nothing.
func TestBookQuotesPassOverLotsThatRoundToNothing(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Book quote zero lots", 1_000_000)
	placeBid(cur, t, market, alice(), 3, 4000)
	placeBid(cur, t, market, alice(), 5, 3000)
	splitFor(cur, bob(), market, 20)
	testing.SetRealm(testing.NewUserRealm(bob()))
	orderbook.SellToBid(cross(cur), market, true, 3000, 6, 1, bob(), 0)

	got, left := QuoteSellWithSweep(market, true, math.I64(1), 4000)
	eqUint(t, "one share at the fresh bid", got, 0)
	eqUint(t, "share left at the fresh bid", left, 1)
	got, left = sellMatchesQuote(cur, t, market, bob(), 1, 3000)
	eqUint(t, "one share past the fresh bid", got, 1)
	eqUint(t, "share left past the fresh bid", left, 0)
	eqUint(t, "fresh bid untouched", orderbook.BidDepth(market, true, 4000), 3)

	placeAsk(cur, t, market, alice(), 2, 5000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(1)
	orderbook.FillAsk(cross(cur), market, true, 5000, 1, 1, bob(), 0)
	placeAsk(cur, t, market, alice(), 5, 6000)
	got, left = buyMatchesQuote(cur, t, market, carol(), 1, 6000)
	eqUint(t, "share past the prepaid ask", got, 1)
	eqUint(t, "collateral left past the prepaid ask", left, 0)
	inventory, _, _ := orderbook.AskInfo(market, true, 5000)
	eqUint(t, "prepaid share stays", inventory, 1)
}
