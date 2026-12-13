package orderbook

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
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

// TestAskLevelCyclesWithTurnoverAndReentry sells one ask level out three times.
// Providers leave through a cancel, a claim or the depleted exit, join between
// partial fills, and come back while they still hold proceeds from an earlier
// cycle. Each provider ends with forty percent of every share it sold.
func TestAskLevelCyclesWithTurnoverAndReentry(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Provider lifecycle ask cycles")
	levels := []int64{4000}

	// Cycle 1: twenty of forty shares sell for 8, so alice earns 6 and bob 2.
	// Bob cancels his other 5 shares, carol joins with 25, and the level sells
	// out: alice earns 6 more and carol 10.
	lifecycleAsk(cur, marketId, alice(), 30, 4000)
	lifecycleAsk(cur, marketId, bob(), 10, 4000)
	lifecycleBuy(cur, t, marketId, 4000, 20, 8, false)
	requireAskPosition(t, "alice after the first fill", marketId, 4000, alice(), 15, 6)
	requireAskPosition(t, "bob after the first fill", marketId, 4000, bob(), 5, 2)
	testing.SetRealm(testing.NewUserRealm(bob()))
	withdrawn, claimed := WithdrawFromPool(cross(cur), marketId, false, 4000, uint256.Zero(), bob())
	eqUint(t, "bob cancel", withdrawn, 5)
	eqUint(t, "bob proceeds at the cancel", claimed, 2)
	lifecycleAsk(cur, marketId, carol(), 25, 4000)
	lifecycleBuy(cur, t, marketId, 4000, 40, 16, false)
	requireAskProceedsMatch(t, marketId, levels, 24)

	// Cycle 2: alice comes back with 10 while she still holds 12, and bob with
	// 30. Alice claims between the two fills.
	lifecycleAsk(cur, marketId, alice(), 10, 4000)
	lifecycleAsk(cur, marketId, bob(), 30, 4000)
	requireAskPosition(t, "alice back", marketId, 4000, alice(), 10, 12)
	requireAskPosition(t, "bob back", marketId, 4000, bob(), 30, 0)
	requireAskPosition(t, "carol out", marketId, 4000, carol(), 0, 10)
	lifecycleBuy(cur, t, marketId, 4000, 20, 8, false)
	eqAmount(t, "alice claim", lifecycleClaimAsk(cur, t, marketId, alice(), 4000), 14)
	lifecycleBuy(cur, t, marketId, 4000, 20, 8, false)
	requireAskProceedsMatch(t, marketId, levels, 40)

	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "bob exit", ExitDepletedAskPool(cross(cur), marketId, false, 4000, bob()), 12)

	// Cycle 3: carol comes back with 20 shares she already holds while her 10
	// from cycle 1 are unclaimed, and cancels 5 after the first fill.
	testing.SetRealm(testing.NewUserRealm(carol()))
	splitTo(cross(cur), t, marketId, 20, carol())
	testing.SetRealm(testing.NewUserRealm(carol()))
	DepositShares(cross(cur), marketId, false, math.I64(20), 4000, carol())
	requireAskPosition(t, "carol back", marketId, 4000, carol(), 20, 10)
	lifecycleBuy(cur, t, marketId, 4000, 10, 4, false)
	testing.SetRealm(testing.NewUserRealm(carol()))
	before := coinOf(carol())
	withdrawn, claimed = WithdrawFromPool(cross(cur), marketId, false, 4000, math.I64(5), carol())
	eqUint(t, "carol cancel", withdrawn, 5)
	eqUint(t, "carol proceeds at the cancel", claimed, coinOf(carol())-before)
	lifecycleBuy(cur, t, marketId, 4000, 5, 2, false)
	requireAskProceedsMatch(t, marketId, levels, 46)

	for _, who := range []address{alice(), bob(), carol()} {
		lifecycleClaimAsk(cur, t, marketId, who, 4000)
	}
	eqAmount(t, "alice proceeds", coinOf(alice()), 16)
	eqAmount(t, "bob proceeds", coinOf(bob()), 14)
	eqAmount(t, "carol proceeds", coinOf(carol()), 16)
	eqUint(t, "bob NO shares", shares.BalanceOf(bob(), sideId(marketId, false)), 5)
	eqUint(t, "carol NO shares", shares.BalanceOf(carol(), sideId(marketId, false)), 5)
	eqUint(t, "dave NO shares", shares.BalanceOf(dave(), sideId(marketId, false)), 115)
	requireAskProceedsMatch(t, marketId, levels, 46)
	checkInvariants(t, marketId)
}

// TestBidLevelCyclesWithTurnoverAndReentry is the bid side of the cycles above.
// Each bidder ends with four shares for every unit of its collateral that the
// level spent.
func TestBidLevelCyclesWithTurnoverAndReentry(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Provider lifecycle bid cycles")
	levels := []int64{2500}
	testing.SetRealm(testing.NewUserRealm(dave()))
	splitTo(cross(cur), t, marketId, 460, dave())

	// Cycle 1: eighty shares spend 20 of 40, so alice acquires 60 and bob 20.
	// Bob cancels his other 5, carol joins with 25, and the level is spent:
	// alice acquires 60 more and carol 100.
	lifecycleBid(cur, marketId, alice(), 30, 2500)
	lifecycleBid(cur, marketId, bob(), 10, 2500)
	lifecycleSell(cur, t, marketId, 2500, 80, 20, false)
	requireBidPosition(t, "alice after the first fill", marketId, 2500, alice(), 15, 60)
	requireBidPosition(t, "bob after the first fill", marketId, 2500, bob(), 5, 20)
	testing.SetRealm(testing.NewUserRealm(bob()))
	withdrawn, claimed := WithdrawFromBidPool(cross(cur), marketId, true, 2500, uint256.Zero(), bob())
	eqUint(t, "bob cancel", withdrawn, 5)
	eqUint(t, "bob shares at the cancel", claimed, 20)
	lifecycleBid(cur, marketId, carol(), 25, 2500)
	lifecycleSell(cur, t, marketId, 2500, 160, 40, false)
	requireBidSharesMatch(t, marketId, levels, 240)

	// Cycle 2: alice comes back with 10 while she still holds 120 shares, and
	// bob with 30. Alice claims between the two fills.
	lifecycleBid(cur, marketId, alice(), 10, 2500)
	lifecycleBid(cur, marketId, bob(), 30, 2500)
	requireBidPosition(t, "alice back", marketId, 2500, alice(), 10, 120)
	requireBidPosition(t, "bob back", marketId, 2500, bob(), 30, 0)
	requireBidPosition(t, "carol out", marketId, 2500, carol(), 0, 100)
	lifecycleSell(cur, t, marketId, 2500, 80, 20, false)
	eqAmount(t, "alice claim", lifecycleClaimBid(cur, t, marketId, alice(), 2500), 140)
	lifecycleSell(cur, t, marketId, 2500, 80, 20, false)
	requireBidSharesMatch(t, marketId, levels, 400)

	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "bob exit", ExitDepletedBidPool(cross(cur), marketId, true, 2500, bob()), 120)

	// Cycle 3: carol comes back with 20 while her 100 shares from cycle 1 are
	// unclaimed, and cancels 5 after the first fill.
	lifecycleBid(cur, marketId, carol(), 20, 2500)
	requireBidPosition(t, "carol back", marketId, 2500, carol(), 20, 100)
	lifecycleSell(cur, t, marketId, 2500, 40, 10, false)
	testing.SetRealm(testing.NewUserRealm(carol()))
	before := math.ToInt64(shares.BalanceOf(carol(), marketId))
	withdrawn, claimed = WithdrawFromBidPool(cross(cur), marketId, true, 2500, math.I64(5), carol())
	eqUint(t, "carol cancel", withdrawn, 5)
	eqUint(t, "carol shares at the cancel", claimed,
		math.ToInt64(shares.BalanceOf(carol(), marketId))-before)
	lifecycleSell(cur, t, marketId, 2500, 20, 5, false)
	requireBidSharesMatch(t, marketId, levels, 460)

	for _, who := range []address{alice(), bob(), carol()} {
		lifecycleClaimBid(cur, t, marketId, who, 2500)
	}
	eqUint(t, "alice shares", shares.BalanceOf(alice(), marketId), 160)
	eqUint(t, "bob shares", shares.BalanceOf(bob(), marketId), 140)
	eqUint(t, "carol shares", shares.BalanceOf(carol(), marketId), 160)
	eqAmount(t, "bob collateral back", coinOf(bob()), 5)
	eqAmount(t, "carol collateral back", coinOf(carol()), 5)
	eqAmount(t, "dave proceeds", coinOf(dave()), 115)
	requireBidSharesMatch(t, marketId, levels, 460)
	checkInvariants(t, marketId)
}

// TestAskRefillByMigrationAndCancels refills a sold out ask level by migrating a
// position into it, empties it again with a cancel and a migration out, and
// refills it once more. Alice, who sold out first, keeps her proceeds through
// every step.
func TestAskRefillByMigrationAndCancels(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Provider lifecycle ask migration")
	levels := []int64{5000, 6000}
	lifecycleAsk(cur, marketId, alice(), 40, 5000)
	lifecycleAsk(cur, marketId, bob(), 40, 6000)
	lifecycleBuy(cur, t, marketId, 5000, 40, 20, false)

	// Bob refills the sold out level with half of his position at 6000.
	testing.SetRealm(testing.NewUserRealm(bob()))
	migrated, claimed := MigrateAskPosition(cross(cur), marketId, false, 6000, 5000, math.I64(20),
		bob())
	eqUint(t, "bob migrated in", migrated, 20)
	eqUint(t, "bob proceeds at 6000", claimed, 0)
	price, depth := BestAsk(marketId, false)
	if price != 5000 {
		t.Fatalf("best ask after the migration: %d", price)
	}
	eqUint(t, "refilled depth", depth, 20)
	eqUint(t, "depth left at 6000", AskDepth(marketId, false, 6000), 20)
	requireAskPosition(t, "alice after the migration", marketId, 5000, alice(), 0, 20)

	// Carol joins, and twenty of the forty shares sell for 10: bob and carol earn
	// 5 each.
	lifecycleAsk(cur, marketId, carol(), 20, 5000)
	lifecycleBuy(cur, t, marketId, 5000, 20, 10, false)
	requireAskProceedsMatch(t, marketId, levels, 30)

	// Carol cancels and bob moves the rest back to 6000, which empties the level
	// without a fill.
	testing.SetRealm(testing.NewUserRealm(carol()))
	withdrawn, claimed := WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), carol())
	eqUint(t, "carol cancel", withdrawn, 10)
	eqUint(t, "carol proceeds at the cancel", claimed, 5)
	testing.SetRealm(testing.NewUserRealm(bob()))
	migrated, claimed = MigrateAskPosition(cross(cur), marketId, false, 5000, 6000, uint256.Zero(),
		bob())
	eqUint(t, "bob migrated out", migrated, 10)
	eqUint(t, "bob proceeds at 5000", claimed, 5)
	price, depth = BestAsk(marketId, false)
	if price != 6000 {
		t.Fatalf("best ask after the cancels: %d", price)
	}
	eqUint(t, "depth at 6000", depth, 30)
	requireAskPosition(t, "alice after the cancels", marketId, 5000, alice(), 0, 20)

	// Carol refills the level a second time, and both levels sell out.
	lifecycleAsk(cur, marketId, carol(), 10, 5000)
	requireAskPosition(t, "carol back", marketId, 5000, carol(), 10, 0)
	lifecycleBuy(cur, t, marketId, 5000, 10, 5, false)
	lifecycleBuy(cur, t, marketId, 6000, 30, 18, false)
	requireAskProceedsMatch(t, marketId, levels, 53)

	eqAmount(t, "alice claim", lifecycleClaimAsk(cur, t, marketId, alice(), 5000), 20)
	eqAmount(t, "bob claim at 6000", lifecycleClaimAsk(cur, t, marketId, bob(), 6000), 18)
	eqAmount(t, "bob claim at 5000", lifecycleClaimAsk(cur, t, marketId, bob(), 5000), 0)
	eqAmount(t, "carol claim", lifecycleClaimAsk(cur, t, marketId, carol(), 5000), 5)
	eqAmount(t, "bob proceeds", coinOf(bob()), 23)
	eqAmount(t, "carol proceeds", coinOf(carol()), 10)
	eqUint(t, "carol NO shares", shares.BalanceOf(carol(), sideId(marketId, false)), 10)
	eqUint(t, "dave NO shares", shares.BalanceOf(dave(), sideId(marketId, false)), 100)
	requireAskProceedsMatch(t, marketId, levels, 53)
	checkInvariants(t, marketId)
}

// TestBidRefillByMigrationAndCancels is the bid side of the case above.
func TestBidRefillByMigrationAndCancels(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Provider lifecycle bid migration")
	levels := []int64{4000, 5000}
	testing.SetRealm(testing.NewUserRealm(dave()))
	splitTo(cross(cur), t, marketId, 175, dave())
	lifecycleBid(cur, marketId, alice(), 20, 5000)
	lifecycleBid(cur, marketId, bob(), 40, 4000)
	lifecycleSell(cur, t, marketId, 5000, 40, 20, false)

	// Bob refills the spent level with half of his collateral at 4000.
	testing.SetRealm(testing.NewUserRealm(bob()))
	migrated, claimed := MigrateBidPosition(cross(cur), marketId, true, 4000, 5000, math.I64(20),
		bob())
	eqUint(t, "bob migrated in", migrated, 20)
	eqUint(t, "bob shares at 4000", claimed, 0)
	price, depth := BestBid(marketId, true)
	if price != 5000 {
		t.Fatalf("best bid after the migration: %d", price)
	}
	eqUint(t, "refilled depth", depth, 20)
	eqUint(t, "depth left at 4000", BidDepth(marketId, true, 4000), 20)
	requireBidPosition(t, "alice after the migration", marketId, 5000, alice(), 0, 40)

	// Carol joins, and forty shares spend 20 of the 40: bob and carol acquire 20
	// each.
	lifecycleBid(cur, marketId, carol(), 20, 5000)
	lifecycleSell(cur, t, marketId, 5000, 40, 20, false)
	requireBidSharesMatch(t, marketId, levels, 80)

	// Carol cancels and bob moves the rest back to 4000, which empties the level
	// without a fill.
	testing.SetRealm(testing.NewUserRealm(carol()))
	withdrawn, claimed := WithdrawFromBidPool(cross(cur), marketId, true, 5000, uint256.Zero(),
		carol())
	eqUint(t, "carol cancel", withdrawn, 10)
	eqUint(t, "carol shares at the cancel", claimed, 20)
	testing.SetRealm(testing.NewUserRealm(bob()))
	migrated, claimed = MigrateBidPosition(cross(cur), marketId, true, 5000, 4000, uint256.Zero(),
		bob())
	eqUint(t, "bob migrated out", migrated, 10)
	eqUint(t, "bob shares at 5000", claimed, 20)
	price, depth = BestBid(marketId, true)
	if price != 4000 {
		t.Fatalf("best bid after the cancels: %d", price)
	}
	eqUint(t, "depth at 4000", depth, 30)
	requireBidPosition(t, "alice after the cancels", marketId, 5000, alice(), 0, 40)

	// Carol refills the level a second time, and both levels are spent.
	lifecycleBid(cur, marketId, carol(), 10, 5000)
	requireBidPosition(t, "carol back", marketId, 5000, carol(), 10, 0)
	lifecycleSell(cur, t, marketId, 5000, 20, 10, false)
	lifecycleSell(cur, t, marketId, 4000, 75, 30, false)
	requireBidSharesMatch(t, marketId, levels, 175)

	eqAmount(t, "alice claim", lifecycleClaimBid(cur, t, marketId, alice(), 5000), 40)
	eqAmount(t, "bob claim at 4000", lifecycleClaimBid(cur, t, marketId, bob(), 4000), 75)
	eqAmount(t, "bob claim at 5000", lifecycleClaimBid(cur, t, marketId, bob(), 5000), 0)
	eqAmount(t, "carol claim", lifecycleClaimBid(cur, t, marketId, carol(), 5000), 20)
	eqUint(t, "bob shares", shares.BalanceOf(bob(), marketId), 95)
	eqUint(t, "carol shares", shares.BalanceOf(carol(), marketId), 40)
	eqAmount(t, "carol collateral back", coinOf(carol()), 10)
	eqAmount(t, "dave proceeds", coinOf(dave()), 80)
	requireBidSharesMatch(t, marketId, levels, 175)
	checkInvariants(t, marketId)
}

// TestAskPayoutsAgreeAcrossFillPathsAndClaimTimings replays one history twice
// with FillAsk and twice with sweeps. In one replay of each pair the providers
// claim after every fill, which includes the moment before the refill; in the
// other they claim once at the end. Every replay pays each provider the same.
func TestAskPayoutsAgreeAcrossFillPathsAndClaimTimings(cur realm, t *testing.T) {
	resetRealm()
	providers := []address{alice(), bob(), carol()}
	names := []string{"alice", "bob", "carol"}
	replay := func(label string, sweep, claimEachFill bool) {
		marketId := newMarket(cur, t, "Provider lifecycle ask replay, "+label)
		before := []int64{}
		for _, who := range providers {
			before = append(before, coinOf(who))
		}
		claim := func() {
			for _, who := range providers {
				lifecycleClaimAsk(cur, t, marketId, who, 4000)
			}
		}
		lifecycleAsk(cur, marketId, alice(), 30, 4000)
		lifecycleAsk(cur, marketId, bob(), 10, 4000)
		lifecycleBuy(cur, t, marketId, 4000, 20, 8, sweep)
		if claimEachFill {
			claim()
		}
		lifecycleAsk(cur, marketId, carol(), 20, 4000)
		lifecycleBuy(cur, t, marketId, 4000, 40, 16, sweep)
		if claimEachFill {
			claim()
		}
		// The level is sold out, and bob and alice refill it.
		lifecycleAsk(cur, marketId, bob(), 20, 4000)
		lifecycleAsk(cur, marketId, alice(), 20, 4000)
		lifecycleBuy(cur, t, marketId, 4000, 20, 8, sweep)
		if claimEachFill {
			claim()
		}
		lifecycleAsk(cur, marketId, carol(), 20, 4000)
		lifecycleBuy(cur, t, marketId, 4000, 40, 16, sweep)
		claim()

		want := []int64{20, 12, 16}
		for i, who := range providers {
			eqAmount(t, label+": "+names[i]+" proceeds", coinOf(who)-before[i], want[i])
		}
		eqUint(t, label+": dave NO shares", shares.BalanceOf(dave(), sideId(marketId, false)), 120)
		eqAmount(t, label+": book collateral", bookBalance(), 0)
		checkInvariants(t, marketId)
	}
	replay("fills, claims at the end", false, false)
	replay("fills, claims after every fill", false, true)
	replay("sweeps, claims at the end", true, false)
	replay("sweeps, claims after every fill", true, true)
}

// TestBidPayoutsAgreeAcrossFillPathsAndClaimTimings is the bid side of the
// replays above, with SellToBid and SweepBids.
func TestBidPayoutsAgreeAcrossFillPathsAndClaimTimings(cur realm, t *testing.T) {
	resetRealm()
	providers := []address{alice(), bob(), carol()}
	names := []string{"alice", "bob", "carol"}
	replay := func(label string, sweep, claimEachFill bool) {
		marketId := newMarket(cur, t, "Provider lifecycle bid replay, "+label)
		testing.SetRealm(testing.NewUserRealm(dave()))
		splitTo(cross(cur), t, marketId, 480, dave())
		daveBefore := coinOf(dave())
		claim := func() {
			for _, who := range providers {
				lifecycleClaimBid(cur, t, marketId, who, 2500)
			}
		}
		lifecycleBid(cur, marketId, alice(), 30, 2500)
		lifecycleBid(cur, marketId, bob(), 10, 2500)
		lifecycleSell(cur, t, marketId, 2500, 80, 20, sweep)
		if claimEachFill {
			claim()
		}
		lifecycleBid(cur, marketId, carol(), 20, 2500)
		lifecycleSell(cur, t, marketId, 2500, 160, 40, sweep)
		if claimEachFill {
			claim()
		}
		// The level is spent, and bob and alice refill it.
		lifecycleBid(cur, marketId, bob(), 20, 2500)
		lifecycleBid(cur, marketId, alice(), 20, 2500)
		lifecycleSell(cur, t, marketId, 2500, 80, 20, sweep)
		if claimEachFill {
			claim()
		}
		lifecycleBid(cur, marketId, carol(), 20, 2500)
		lifecycleSell(cur, t, marketId, 2500, 160, 40, sweep)
		claim()

		want := []int64{200, 120, 160}
		for i, who := range providers {
			eqUint(t, label+": "+names[i]+" shares", shares.BalanceOf(who, marketId), want[i])
		}
		eqAmount(t, label+": dave proceeds", coinOf(dave())-daveBefore, 120)
		eqAmount(t, label+": book collateral", bookBalance(), 0)
		checkInvariants(t, marketId)
	}
	replay("fills, claims at the end", false, false)
	replay("fills, claims after every fill", false, true)
	replay("sweeps, claims at the end", true, false)
	replay("sweeps, claims after every fill", true, true)
}
