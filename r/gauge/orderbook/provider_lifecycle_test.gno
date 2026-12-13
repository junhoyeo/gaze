package orderbook

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/shares"
)

// These tests follow the providers of a price level through public calls only:
// complete fills, refills of an empty level while earlier providers still hold
// what they earned, partial turnover, reentry, cancels and migrations. Every
// amount divides exactly, so each expected payout is an exact integer, and the
// checks compare balances and position views, never the internal units of a
// pool.
//
// Alice, bob and carol provide liquidity, and dave trades against them. The
// providers are paid only at the levels of their test, so their balances are
// their payouts.

// The helpers that make paid calls are function values:
// runtime.AssertOriginCall counts named call frames, and a closure of this
// realm adds none.

// lifecycleAsk mints shares for a provider and offers the NO side at a level.
// The provider keeps the YES side.
var lifecycleAsk = func(cur realm, marketId string, who address, amount, priceBps int64) {
	testing.SetRealm(testing.NewUserRealm(who))
	fundBook(amount)
	MintAndPool(cross(cur), marketId, amount, true, priceBps, who)
}

// lifecycleBuy buys NO shares at one level for dave and pays exactly the cost,
// with FillAsk or with a sweep capped at that level.
var lifecycleBuy = func(cur realm, t *testing.T, marketId string, priceBps, sharesWanted,
	cost int64, sweep bool) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(dave()))
	fundBook(cost)
	if sweep {
		bought, used, _ := SweepAsks(cross(cur), marketId, false, cost, priceBps, sharesWanted,
			dave(), dave(), 0)
		eqUint(t, "swept shares", bought, sharesWanted)
		eqUint(t, "swept collateral", used, cost)
		return
	}
	bought, paid := FillAsk(cross(cur), marketId, false, priceBps, sharesWanted, cost, dave(), 0)
	eqUint(t, "bought shares", bought, sharesWanted)
	eqUint(t, "paid collateral", paid, cost)
}

// lifecycleBid places a provider's collateral on a YES bid level.
var lifecycleBid = func(cur realm, marketId string, who address, amount, priceBps int64) {
	testing.SetRealm(testing.NewUserRealm(who))
	fundBook(amount)
	CreateBidPool(cross(cur), marketId, amount, true, priceBps, who)
}

// lifecycleSell sells YES shares of dave into one bid level, with SellToBid or
// with a sweep floored at that level.
var lifecycleSell = func(cur realm, t *testing.T, marketId string, priceBps, sharesIn,
	proceeds int64, sweep bool) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(dave()))
	if sweep {
		received, used, _ := SweepBids(cross(cur), marketId, true, math.I64(sharesIn), priceBps,
			math.I64(proceeds), dave(), 0)
		eqUint(t, "swept proceeds", received, proceeds)
		eqUint(t, "swept shares", used, sharesIn)
		return
	}
	sold, received := SellToBid(cross(cur), marketId, true, priceBps, math.I64(sharesIn),
		math.I64(proceeds), dave(), 0)
	eqUint(t, "sold shares", sold, sharesIn)
	eqUint(t, "seller proceeds", received, proceeds)
}

// lifecycleClaimAsk claims a provider's proceeds at a NO ask level and returns
// what the provider received, which must be what the call reported.
var lifecycleClaimAsk = func(cur realm, t *testing.T, marketId string, who address,
	priceBps int64) int64 {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	before := coinOf(who)
	claimed := ClaimProceeds(cross(cur), marketId, false, priceBps, who)
	received := coinOf(who) - before
	eqUint(t, "reported proceeds", claimed, received)
	return received
}

// lifecycleClaimBid claims a provider's shares at a YES bid level and returns
// what the provider received, which must be what the call reported.
var lifecycleClaimBid = func(cur realm, t *testing.T, marketId string, who address,
	priceBps int64) int64 {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	before := math.ToInt64(shares.BalanceOf(who, marketId))
	claimed := ClaimBidShares(cross(cur), marketId, true, priceBps, who)
	received := math.ToInt64(shares.BalanceOf(who, marketId)) - before
	eqUint(t, "reported shares", claimed, received)
	return received
}

func eqAmount(t *testing.T, label string, got, want int64) {
	t.Helper()
	if got != want {
		t.Fatalf("%s: got %d, want %d", label, got, want)
	}
}

// requireAskPosition checks the shares a provider can still withdraw from a NO
// ask level and the proceeds it can claim there.
func requireAskPosition(t *testing.T, label, marketId string, priceBps int64, who address,
	withdrawable, pending int64) {
	t.Helper()
	_, gotWithdrawable, gotPending, _ := AskPositionOf(marketId, false, priceBps, who)
	eqUint(t, label+" withdrawable", gotWithdrawable, withdrawable)
	eqUint(t, label+" pending", gotPending, pending)
}

// requireBidPosition checks the collateral a provider can still withdraw from a
// YES bid level and the shares it can claim there.
func requireBidPosition(t *testing.T, label, marketId string, priceBps int64, who address,
	withdrawable, pending int64) {
	t.Helper()
	_, gotWithdrawable, gotPending, _ := BidPositionOf(marketId, true, priceBps, who)
	eqUint(t, label+" withdrawable", gotWithdrawable, withdrawable)
	eqUint(t, label+" pending", gotPending, pending)
}

// requireAskProceedsMatch checks that what the providers took from the NO ask
// levels and can still claim there adds up to what dave paid, so no provider
// earned more than the fills brought in, and that the book holds exactly the
// unclaimed part.
func requireAskProceedsMatch(t *testing.T, marketId string, prices []int64, invoiced int64) {
	t.Helper()
	taken, pending := int64(0), int64(0)
	for _, who := range []address{alice(), bob(), carol()} {
		taken += coinOf(who)
		for _, priceBps := range prices {
			_, _, claimable, _ := AskPositionOf(marketId, false, priceBps, who)
			pending += math.ToInt64(claimable)
		}
	}
	if taken+pending != invoiced {
		t.Fatalf("providers took %d and can claim %d, but the fills brought in %d",
			taken, pending, invoiced)
	}
	if bookBalance() != pending {
		t.Fatalf("the book holds %d for %d of unclaimed proceeds", bookBalance(), pending)
	}
}

// requireBidSharesMatch checks that the shares the providers took from the YES
// bid levels and can still claim there add up to what dave sold, that the book
// holds exactly the unclaimed shares, and that its collateral is the unspent
// depth of the levels.
func requireBidSharesMatch(t *testing.T, marketId string, prices []int64, delivered int64) {
	t.Helper()
	taken, pending, depth := int64(0), int64(0), int64(0)
	for _, who := range []address{alice(), bob(), carol()} {
		taken += math.ToInt64(shares.BalanceOf(who, marketId))
		for _, priceBps := range prices {
			_, _, claimable, _ := BidPositionOf(marketId, true, priceBps, who)
			pending += math.ToInt64(claimable)
		}
	}
	for _, priceBps := range prices {
		depth += math.ToInt64(BidDepth(marketId, true, priceBps))
	}
	if taken+pending != delivered {
		t.Fatalf("providers took %d shares and can claim %d, but sellers delivered %d",
			taken, pending, delivered)
	}
	if held := math.ToInt64(shares.BalanceOf(bookAddr(), marketId)); held != pending {
		t.Fatalf("the book holds %d shares for %d unclaimed", held, pending)
	}
	if bookBalance() != depth {
		t.Fatalf("the book holds %d collateral for %d of bid depth", bookBalance(), depth)
	}
}

// TestDepletedAskLevelRefillsBeforeProvidersClaim fills an ask level completely
// and refills it while both providers still hold their proceeds. The refill
// earns only from its own fills, and the first providers keep what they earned
// whether they claim between those fills or after them.
func TestDepletedAskLevelRefillsBeforeProvidersClaim(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Provider lifecycle ask refill")
	levels := []int64{5000}
	lifecycleAsk(cur, marketId, alice(), 40, 5000)
	lifecycleAsk(cur, marketId, bob(), 40, 5000)

	// Eighty shares at fifty percent cost 40, so alice and bob earn 20 each.
	lifecycleBuy(cur, t, marketId, 5000, 80, 40, false)
	if price, _ := BestAsk(marketId, false); price != 0 {
		t.Fatalf("an empty level is listed at %d", price)
	}
	requireAskProceedsMatch(t, marketId, levels, 40)

	// Carol refills the level before anyone claims.
	lifecycleAsk(cur, marketId, carol(), 40, 5000)
	price, depth := BestAsk(marketId, false)
	if price != 5000 {
		t.Fatalf("best ask after the refill: %d", price)
	}
	eqUint(t, "refilled depth", depth, 40)
	requireAskPosition(t, "alice after the refill", marketId, 5000, alice(), 0, 20)
	requireAskPosition(t, "bob after the refill", marketId, 5000, bob(), 0, 20)
	requireAskPosition(t, "carol after the refill", marketId, 5000, carol(), 40, 0)

	// The refill sells in two halves, and alice claims between them.
	lifecycleBuy(cur, t, marketId, 5000, 20, 10, false)
	requireAskPosition(t, "carol after half", marketId, 5000, carol(), 20, 10)
	requireAskPosition(t, "bob after half", marketId, 5000, bob(), 0, 20)
	eqAmount(t, "alice claim", lifecycleClaimAsk(cur, t, marketId, alice(), 5000), 20)
	lifecycleBuy(cur, t, marketId, 5000, 20, 10, false)
	requireAskProceedsMatch(t, marketId, levels, 60)

	eqAmount(t, "bob claim", lifecycleClaimAsk(cur, t, marketId, bob(), 5000), 20)
	eqAmount(t, "carol claim", lifecycleClaimAsk(cur, t, marketId, carol(), 5000), 20)
	for _, who := range []address{alice(), bob(), carol()} {
		eqAmount(t, "second claim", lifecycleClaimAsk(cur, t, marketId, who, 5000), 0)
	}
	eqUint(t, "dave NO shares", shares.BalanceOf(dave(), sideId(marketId, false)), 120)
	requireAskProceedsMatch(t, marketId, levels, 60)
	checkInvariants(t, marketId)
}

// TestDepletedBidLevelRefillsBeforeProvidersClaim is the bid side of the case
// above: a bid level spends all of its collateral, carol refills it before the
// first bidders claim, and every bidder takes exactly the shares bought with
// its own collateral.
func TestDepletedBidLevelRefillsBeforeProvidersClaim(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Provider lifecycle bid refill")
	levels := []int64{5000}
	testing.SetRealm(testing.NewUserRealm(dave()))
	splitTo(cross(cur), t, marketId, 120, dave())
	lifecycleBid(cur, marketId, alice(), 20, 5000)
	lifecycleBid(cur, marketId, bob(), 20, 5000)

	// Eighty shares at fifty percent spend all 40, so alice and bob acquire 40
	// each.
	lifecycleSell(cur, t, marketId, 5000, 80, 40, false)
	if price, _ := BestBid(marketId, true); price != 0 {
		t.Fatalf("an empty level is listed at %d", price)
	}
	requireBidSharesMatch(t, marketId, levels, 80)

	// Carol refills the level before anyone claims.
	lifecycleBid(cur, marketId, carol(), 20, 5000)
	price, depth := BestBid(marketId, true)
	if price != 5000 {
		t.Fatalf("best bid after the refill: %d", price)
	}
	eqUint(t, "refilled depth", depth, 20)
	requireBidPosition(t, "alice after the refill", marketId, 5000, alice(), 0, 40)
	requireBidPosition(t, "bob after the refill", marketId, 5000, bob(), 0, 40)
	requireBidPosition(t, "carol after the refill", marketId, 5000, carol(), 20, 0)

	// The refill fills in two halves, and alice claims between them.
	lifecycleSell(cur, t, marketId, 5000, 20, 10, false)
	requireBidPosition(t, "carol after half", marketId, 5000, carol(), 10, 20)
	requireBidPosition(t, "bob after half", marketId, 5000, bob(), 0, 40)
	eqAmount(t, "alice claim", lifecycleClaimBid(cur, t, marketId, alice(), 5000), 40)
	lifecycleSell(cur, t, marketId, 5000, 20, 10, false)
	requireBidSharesMatch(t, marketId, levels, 120)

	eqAmount(t, "bob claim", lifecycleClaimBid(cur, t, marketId, bob(), 5000), 40)
	eqAmount(t, "carol claim", lifecycleClaimBid(cur, t, marketId, carol(), 5000), 40)
	for _, who := range []address{alice(), bob(), carol()} {
		eqAmount(t, "second claim", lifecycleClaimBid(cur, t, marketId, who, 5000), 0)
	}
	eqAmount(t, "dave proceeds", coinOf(dave()), 60)
	requireBidSharesMatch(t, marketId, levels, 120)
	checkInvariants(t, marketId)
}
