package orderbook

import (
	"fmt"
	"strconv"
	"strings"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

func erin() address {
	return testutils.TestAddress("erin")
}

// placeAsk mints amount pairs for who and places the NO side on sale. The
// helpers that pay are function values: runtime.AssertOriginCall counts named
// call frames, and a closure of this realm adds none.
var placeAsk = func(cur realm, t *testing.T, marketId string, who address, amount, priceBps int64) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	fundBook(amount)
	MintAndPool(cross(cur), marketId, amount, true, priceBps, who)
}

// buyAsk buys NO shares at one level for dave and returns the cost.
var buyAsk = func(cur realm, t *testing.T, marketId string, shareCount, priceBps int64) *uint256.Uint {
	t.Helper()
	cost := math.MulDivUp(math.I64(shareCount), math.I64(priceBps), math.I64(Bps))
	testing.SetRealm(testing.NewUserRealm(dave()))
	fundBook(math.ToInt64(cost))
	_, paid := FillAsk(cross(cur), marketId, false, priceBps, shareCount, 0, dave(), 0)
	return paid
}

// askPending returns the collateral a claim of who would pay at one level.
func askPending(marketId string, who address, priceBps int64) *uint256.Uint {
	_, _, pending, _ := AskPositionOf(marketId, false, priceBps, who)
	return pending
}

// askWithdrawable returns the shares who can withdraw from one level.
func askWithdrawable(marketId string, who address, priceBps int64) *uint256.Uint {
	_, withdrawable, _, _ := AskPositionOf(marketId, false, priceBps, who)
	return withdrawable
}

func claimAskAs(cur realm, marketId string, who address, priceBps int64) *uint256.Uint {
	testing.SetRealm(testing.NewUserRealm(who))
	return ClaimProceeds(cross(cur), marketId, false, priceBps, who)
}

// TestFilledAskLevelRefillsWhileDormantPositionsWait fills a level of two
// providers, refills it at once, and fills it again with an old provider back
// in. Each cycle pays its own providers, whatever the order of the claims.
func TestFilledAskLevelRefillsWhileDormantPositionsWait(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook ask cycles")
	placeAsk(cur, t, marketId, alice(), 60, 5000)
	placeAsk(cur, t, marketId, bob(), 40, 5000)
	eqUint(t, "first cycle cost", buyAsk(cur, t, marketId, 100, 5000), 50)
	eqUint(t, "alice dormant pending", askPending(marketId, alice(), 5000), 30)
	eqUint(t, "bob dormant pending", askPending(marketId, bob(), 5000), 20)
	eqUint(t, "alice dormant withdrawable", askWithdrawable(marketId, alice(), 5000), 0)
	checkInvariants(t, marketId)

	// Carol refills the level without waiting for alice and bob.
	placeAsk(cur, t, marketId, carol(), 50, 5000)
	eqUint(t, "second cycle cost", buyAsk(cur, t, marketId, 20, 5000), 10)
	eqUint(t, "carol pending", askPending(marketId, carol(), 5000), 10)
	eqUint(t, "carol withdrawable", askWithdrawable(marketId, carol(), 5000), 30)
	eqUint(t, "alice pending unchanged", askPending(marketId, alice(), 5000), 30)
	checkInvariants(t, marketId)

	// Alice returns with a new deposit; her first cycle payout stays hers.
	placeAsk(cur, t, marketId, alice(), 10, 5000)
	eqUint(t, "alice pending after rejoining", askPending(marketId, alice(), 5000), 30)
	eqUint(t, "alice withdrawable after rejoining", askWithdrawable(marketId, alice(), 5000), 10)
	eqUint(t, "second cycle close", buyAsk(cur, t, marketId, 40, 5000), 20)
	eqUint(t, "alice pending", askPending(marketId, alice(), 5000), 35)
	eqUint(t, "carol pending after the close", askPending(marketId, carol(), 5000), 25)
	checkInvariants(t, marketId)

	eqUint(t, "carol claim", claimAskAs(cur, marketId, carol(), 5000), 25)
	eqUint(t, "bob claim", claimAskAs(cur, marketId, bob(), 5000), 20)
	eqUint(t, "alice claim", claimAskAs(cur, marketId, alice(), 5000), 35)
	eqUint(t, "owed after the claims", OwedOf(marketId), 0)
	if bookBalance() != 0 {
		t.Fatalf("realm retained %d", bookBalance())
	}
	if ended.Size() != 0 {
		t.Fatalf("%d ended cycle records remain after every claim", ended.Size())
	}
	checkInvariants(t, marketId)
}

// placeBid escrows amount collateral for who on the YES side of one level.
var placeBid = func(cur realm, t *testing.T, marketId string, who address, amount, priceBps int64) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	fundBook(amount)
	CreateBidPool(cross(cur), marketId, amount, true, priceBps, who)
}

// sellBid sells YES shares that dave holds into one level and returns the
// collateral he receives.
func sellBid(cur realm, t *testing.T, marketId string, shareCount, priceBps int64) *uint256.Uint {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(dave()))
	splitTo(cross(cur), t, marketId, shareCount, dave())
	testing.SetRealm(testing.NewUserRealm(dave()))
	_, got := SellToBid(cross(cur), marketId, true, priceBps, math.I64(shareCount),
		uint256.Zero(), dave(), 0)
	return got
}

func bidPending(marketId string, who address, priceBps int64) *uint256.Uint {
	_, _, pending, _ := BidPositionOf(marketId, true, priceBps, who)
	return pending
}

func bidWithdrawable(marketId string, who address, priceBps int64) *uint256.Uint {
	_, withdrawable, _, _ := BidPositionOf(marketId, true, priceBps, who)
	return withdrawable
}

func claimBidAs(cur realm, marketId string, who address, priceBps int64) *uint256.Uint {
	testing.SetRealm(testing.NewUserRealm(who))
	return ClaimBidShares(cross(cur), marketId, true, priceBps, who)
}

// TestFilledBidLevelRefillsWhileDormantPositionsWait is the bid side of the
// cycle test: sellers empty a level, new collateral joins at once, and every
// bidder takes exactly the shares of its own cycles.
func TestFilledBidLevelRefillsWhileDormantPositionsWait(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook bid cycles")
	placeBid(cur, t, marketId, alice(), 60, 5000)
	placeBid(cur, t, marketId, bob(), 40, 5000)
	eqUint(t, "first cycle collateral", sellBid(cur, t, marketId, 200, 5000), 100)
	eqUint(t, "alice dormant shares", bidPending(marketId, alice(), 5000), 120)
	eqUint(t, "bob dormant shares", bidPending(marketId, bob(), 5000), 80)
	checkInvariants(t, marketId)

	placeBid(cur, t, marketId, carol(), 50, 5000)
	eqUint(t, "second cycle collateral", sellBid(cur, t, marketId, 40, 5000), 20)
	eqUint(t, "carol shares", bidPending(marketId, carol(), 5000), 40)
	eqUint(t, "carol withdrawable", bidWithdrawable(marketId, carol(), 5000), 30)

	placeBid(cur, t, marketId, alice(), 10, 5000)
	eqUint(t, "alice shares after rejoining", bidPending(marketId, alice(), 5000), 120)
	eqUint(t, "second cycle close", sellBid(cur, t, marketId, 80, 5000), 40)
	eqUint(t, "alice shares", bidPending(marketId, alice(), 5000), 140)
	eqUint(t, "carol shares after the close", bidPending(marketId, carol(), 5000), 100)
	checkInvariants(t, marketId)

	eqUint(t, "alice claim", claimBidAs(cur, marketId, alice(), 5000), 140)
	eqUint(t, "carol claim", claimBidAs(cur, marketId, carol(), 5000), 100)
	eqUint(t, "bob claim", claimBidAs(cur, marketId, bob(), 5000), 80)
	eqUint(t, "alice YES", shares.BalanceOf(alice(), marketId), 140)
	eqUint(t, "book YES", shares.BalanceOf(bookAddr(), marketId), 0)
	eqUint(t, "owed after the claims", OwedOf(marketId), 0)
	checkInvariants(t, marketId)
}

// TestRepeatedCyclesWithdrawAndClaim runs five cycles at one level. In each,
// alice and bob deposit, a partial fill pays both, bob takes part of his
// shares back, and a fill empties the level. Bob claims as he goes and alice
// only at the end; both receive exactly what their shares earned.
func TestRepeatedCyclesWithdrawAndClaim(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook repeated cycles")
	bobPaid := uint256.Zero()
	for cycle := 0; cycle < 5; cycle++ {
		placeAsk(cur, t, marketId, alice(), 30, 4000)
		placeAsk(cur, t, marketId, bob(), 20, 4000)
		eqUint(t, "partial fill cost", buyAsk(cur, t, marketId, 25, 4000), 10)
		// Bob's payout of a cycle he did not claim waits in his position.
		carry := int64(0)
		if cycle%2 == 1 {
			carry = 2
		}
		eqUint(t, "bob pending", askPending(marketId, bob(), 4000), 4+carry)

		testing.SetRealm(testing.NewUserRealm(bob()))
		withdrawn, claimed := WithdrawFromPool(cross(cur), marketId, false, 4000, math.I64(5), bob())
		eqUint(t, "bob withdrawn", withdrawn, 5)
		eqUint(t, "bob claimed with the withdrawal", claimed, 4+carry)
		bobPaid = math.Add(bobPaid, claimed)
		eqUint(t, "alice withdrawable", askWithdrawable(marketId, alice(), 4000), 15)
		eqUint(t, "bob withdrawable", askWithdrawable(marketId, bob(), 4000), 5)

		eqUint(t, "closing fill cost", buyAsk(cur, t, marketId, 20, 4000), 8)
		eqUint(t, "bob closing pending", askPending(marketId, bob(), 4000), 2)
		if cycle%2 == 1 {
			eqUint(t, "bob claim", claimAskAs(cur, marketId, bob(), 4000), 2)
			bobPaid = math.Add(bobPaid, math.I64(2))
		}
		checkInvariants(t, marketId)
	}
	bobPaid = math.Add(bobPaid, claimAskAs(cur, marketId, bob(), 4000))
	eqUint(t, "bob paid in total", bobPaid, 30)
	eqUint(t, "alice paid in total", claimAskAs(cur, marketId, alice(), 4000), 60)
	eqUint(t, "bob NO shares", shares.BalanceOf(bob(), sideId(marketId, false)), 25)
	eqUint(t, "owed after the claims", OwedOf(marketId), 0)
	if ended.Size() != 0 {
		t.Fatalf("%d ended cycle records remain", ended.Size())
	}
	checkInvariants(t, marketId)
}

// TestRepeatedPartialFillsKeepPrecision buys all but one share of a level
// twelve times and refills it each time, which takes P through three
// rescalings, and a fourth when a withdrawal folds the last fill. The units of
// the level stay within 10^9 per share, and a provider that joins afterwards
// shares the next fill exactly in proportion.
func TestRepeatedPartialFillsKeepPrecision(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook repeated partial fills")
	placeAsk(cur, t, marketId, alice(), 1000, 5000)
	for round := 0; round < 12; round++ {
		eqUint(t, "round cost", buyAsk(cur, t, marketId, 999, 5000), 500)
		eqUint(t, "alice withdrawable after the fill", askWithdrawable(marketId, alice(), 5000), 1)
		placeAsk(cur, t, marketId, alice(), 999, 5000)
		depth, units, _ := AskInfo(marketId, false, 5000)
		eqUint(t, "depth after the refill", depth, 1000)
		if units.Gt(math.Mul(depth, scaleFactor())) {
			t.Fatalf("units grew to %s for a depth of %s", units.String(), depth.String())
		}
	}
	live := existingAskPool(marketId, false, 5000).Account.Live
	if live.Scale != 3 || !live.Product.Eq(minProduct()) {
		t.Fatalf("scale %d, product %s", live.Scale, live.Product.String())
	}
	eqUint(t, "alice pending after twelve rounds", askPending(marketId, alice(), 5000), 6000)

	placeAsk(cur, t, marketId, carol(), 1000, 5000)
	eqUint(t, "shared fill cost", buyAsk(cur, t, marketId, 1000, 5000), 500)
	eqUint(t, "alice withdrawable", askWithdrawable(marketId, alice(), 5000), 500)
	eqUint(t, "carol withdrawable", askWithdrawable(marketId, carol(), 5000), 500)
	eqUint(t, "alice pending", askPending(marketId, alice(), 5000), 6250)
	eqUint(t, "carol pending", askPending(marketId, carol(), 5000), 250)

	testing.SetRealm(testing.NewUserRealm(carol()))
	withdrawn, claimed := WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), carol())
	eqUint(t, "carol withdrawn", withdrawn, 500)
	eqUint(t, "carol claimed", claimed, 250)
	live = existingAskPool(marketId, false, 5000).Account.Live
	if live.Scale != 4 {
		t.Fatalf("scale after the withdrawal folded the shared fill: %d", live.Scale)
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	withdrawn, claimed = WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), alice())
	eqUint(t, "alice withdrawn", withdrawn, 500)
	eqUint(t, "alice claimed", claimed, 6250)
	eqUint(t, "depth at the end", AskDepth(marketId, false, 5000), 0)
	eqUint(t, "owed at the end", OwedOf(marketId), 0)
	checkInvariants(t, marketId)
}

// TestRoundedPayoutsStayReserved splits a payout that does not divide: three
// providers of one share each sell all three for one unit of collateral. Each
// reads a third, rounded up to a fine unit, so every claim pays nothing and
// keeps its third as carry. No position takes the others' thirds, and the unit
// stays with the realm.
func TestRoundedPayoutsStayReserved(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook rounded ask payout")
	providers := []address{alice(), bob(), carol()}
	for _, who := range providers {
		placeAsk(cur, t, marketId, who, 1, 3333)
	}
	eqUint(t, "cost of three shares", buyAsk(cur, t, marketId, 3, 3333), 1)
	poolId := AskPoolId(marketId, false, 3333)
	for _, who := range providers {
		eqUint(t, "pending", askPending(marketId, who, 3333), 0)
		eqUint(t, "claim", claimAskAs(cur, marketId, who, 3333), 0)
		eqUint(t, "repeated claim", claimAskAs(cur, marketId, who, 3333), 0)
		u := existingPosition(askPositions, poolId, who)
		eqUint(t, "carry", u.Accrued, 333_333_333_333_333_334)
	}
	eqUint(t, "owed", OwedOf(marketId), 1)
	if ended.Size() != 0 {
		t.Fatalf("%d ended cycle records remain", ended.Size())
	}
	checkInvariants(t, marketId)
}

// TestLastWithdrawalReservesTheLeftovers shows that a level never keeps
// inventory nobody can take. Three providers of three shares lose four to a
// fill, so each holds five thirds and can withdraw one share. When the last
// of them withdraws, the two shares their fractions add up to become
// reserved, the level leaves the book, and the next deposit starts clean.
func TestLastWithdrawalReservesTheLeftovers(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook last withdrawal")
	providers := []address{alice(), bob(), carol()}
	for _, who := range providers {
		placeAsk(cur, t, marketId, who, 3, 5000)
	}
	eqUint(t, "fill cost", buyAsk(cur, t, marketId, 4, 5000), 2)
	for _, who := range providers {
		eqUint(t, "withdrawable", askWithdrawable(marketId, who, 5000), 1)
		testing.SetRealm(testing.NewUserRealm(who))
		withdrawn, claimed := WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), who)
		eqUint(t, "withdrawn", withdrawn, 1)
		eqUint(t, "claimed", claimed, 0)
		checkInvariants(t, marketId)
	}
	a := existingAskPool(marketId, false, 5000).Account
	eqUint(t, "depth", AskDepth(marketId, false, 5000), 0)
	eqUint(t, "reserved shares", a.ReservedInventory, 2)
	eqUint(t, "collateral kept for the providers' carry", OwedOf(marketId), 2)
	if price, _ := BestAsk(marketId, false); price != 0 {
		t.Fatalf("a level of reserved shares is listed at %d", price)
	}

	placeAsk(cur, t, marketId, erin(), 5, 5000)
	eqUint(t, "new cycle depth", AskDepth(marketId, false, 5000), 5)
	eqUint(t, "new provider withdrawable", askWithdrawable(marketId, erin(), 5000), 5)
	checkInvariants(t, marketId)
}

// TestLastExitReservesTheLeftovers is the bid side with exits. Three bidders
// of one unit buy four shares for two units, so each holds a third of a unit
// and a share and a third. Each exit pays one share; the last one closes the
// cycle and reserves the unit of collateral left.
func TestLastExitReservesTheLeftovers(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook last exit")
	providers := []address{alice(), bob(), carol()}
	for _, who := range providers {
		placeBid(cur, t, marketId, who, 1, 3333)
	}
	eqUint(t, "collateral for four shares", sellBid(cur, t, marketId, 4, 3333), 2)
	for _, who := range providers {
		eqUint(t, "withdrawable", bidWithdrawable(marketId, who, 3333), 0)
		eqUint(t, "pending", bidPending(marketId, who, 3333), 1)
		testing.SetRealm(testing.NewUserRealm(who))
		eqUint(t, "exit", ExitDepletedBidPool(cross(cur), marketId, true, 3333, who), 1)
		checkInvariants(t, marketId)
	}
	a := existingBidPool(marketId, true, 3333).Account
	eqUint(t, "depth", BidDepth(marketId, true, 3333), 0)
	eqUint(t, "reserved collateral", a.ReservedInventory, 1)
	eqUint(t, "owed", OwedOf(marketId), 1)
	eqUint(t, "shares kept for the bidders' carry", shares.BalanceOf(bookAddr(), marketId), 1)
	if price, _ := BestBid(marketId, true); price != 0 {
		t.Fatalf("a level of reserved collateral is listed at %d", price)
	}
}

// TestClaimsAfterLeavingNeedNoRecord covers positions that left their cycle:
// by the last withdrawal, by a migration and by settling after a fill. Their
// later claims, repeated, pay nothing more and need no cycle record.
func TestClaimsAfterLeavingNeedNoRecord(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook claims after leaving")

	// The last provider of an ask level cancels everything, then claims.
	placeAsk(cur, t, marketId, alice(), 10, 5000)
	eqUint(t, "ask fill", buyAsk(cur, t, marketId, 4, 5000), 2)
	testing.SetRealm(testing.NewUserRealm(alice()))
	withdrawn, claimed := WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), alice())
	eqUint(t, "alice withdrawn", withdrawn, 6)
	eqUint(t, "alice claimed", claimed, 2)
	eqUint(t, "alice claim after leaving", claimAskAs(cur, marketId, alice(), 5000), 0)
	eqUint(t, "alice second claim", claimAskAs(cur, marketId, alice(), 5000), 0)

	// The last provider of a level migrates away, then claims at the old level.
	placeAsk(cur, t, marketId, bob(), 10, 4000)
	eqUint(t, "fill before the migration", buyAsk(cur, t, marketId, 5, 4000), 2)
	testing.SetRealm(testing.NewUserRealm(bob()))
	migrated, claimed := MigrateAskPosition(cross(cur), marketId, false, 4000, 6000, uint256.Zero(), bob())
	eqUint(t, "bob migrated", migrated, 5)
	eqUint(t, "bob claimed", claimed, 2)
	eqUint(t, "bob claim at the old level", claimAskAs(cur, marketId, bob(), 4000), 0)
	eqUint(t, "bob second claim at the old level", claimAskAs(cur, marketId, bob(), 4000), 0)

	// A dormant provider settles, which drops the record, and claims again.
	eqUint(t, "fill that empties 6000", buyAsk(cur, t, marketId, 5, 6000), 3)
	eqUint(t, "bob claim of the ended cycle", claimAskAs(cur, marketId, bob(), 6000), 3)
	if ended.Size() != 0 {
		t.Fatalf("%d ended cycle records remain", ended.Size())
	}
	eqUint(t, "bob claim without a record", claimAskAs(cur, marketId, bob(), 6000), 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "exit after everything was paid", "caller has no position", func() {
		ExitDepletedAskPool(cross(cur), marketId, false, 6000, bob())
	})
	checkInvariants(t, marketId)
}

// TestViewsIgnoreOtherProviders checks that only fills and a provider's own
// actions change what it reads. Alice and bob place three shares each, a fill
// takes one, and alice withdraws two, leaving half a share behind. Bob holds
// two and a half shares; neither alice's fraction nor a later deposit by
// carol, nor claims by others, change his view.
func TestViewsIgnoreOtherProviders(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook views ignore others")
	placeAsk(cur, t, marketId, alice(), 3, 5000)
	placeAsk(cur, t, marketId, bob(), 3, 5000)
	eqUint(t, "fill of one share", buyAsk(cur, t, marketId, 1, 5000), 1)
	bobView := func(label string) {
		scaled, withdrawable, pending, paid := AskPositionOf(marketId, false, 5000, bob())
		eqUint(t, label+" units", scaled, 3)
		eqUint(t, label+" withdrawable", withdrawable, 2)
		eqUint(t, label+" pending", pending, 0)
		eqUint(t, label+" paid", paid, 0)
	}
	bobView("after the fill")

	testing.SetRealm(testing.NewUserRealm(alice()))
	withdrawn, _ := WithdrawFromPool(cross(cur), marketId, false, 5000, math.I64(2), alice())
	eqUint(t, "alice withdrawn", withdrawn, 2)
	bobView("after alice's withdrawal")
	placeAsk(cur, t, marketId, carol(), 1, 5000)
	bobView("after carol's deposit")
	eqUint(t, "alice claim", claimAskAs(cur, marketId, alice(), 5000), 0)
	bobView("after alice's claim")

	// The next fill takes half of the four shares: bob's two and a half lose
	// one and a quarter and earn five eighths of a unit, one and an eighth in
	// all with his half from the first fill.
	eqUint(t, "fill of two shares", buyAsk(cur, t, marketId, 2, 5000), 1)
	eqUint(t, "bob withdrawable after the second fill", askWithdrawable(marketId, bob(), 5000), 1)
	eqUint(t, "bob pending after the second fill", askPending(marketId, bob(), 5000), 1)
	checkInvariants(t, marketId)
}

// claimTimingRun plays one sequence of deposits, fills and a withdrawal at a
// level priced at 3333, where no fill divides evenly, and returns what each
// of alice, bob and carol was paid in all. With claimEach every provider also
// claims after every fill.
var claimTimingRun = func(cur realm, t *testing.T, marketId string, claimEach bool) []*uint256.Uint {
	providers := []address{alice(), bob(), carol()}
	paid := []*uint256.Uint{uint256.Zero(), uint256.Zero(), uint256.Zero()}
	claimAll := func() {
		for i, who := range providers {
			paid[i] = math.Add(paid[i], claimAskAs(cur, marketId, who, 3333))
		}
	}
	placeAsk(cur, t, marketId, alice(), 7, 3333)
	placeAsk(cur, t, marketId, bob(), 11, 3333)
	buyAsk(cur, t, marketId, 5, 3333)
	if claimEach {
		claimAll()
	}
	placeAsk(cur, t, marketId, carol(), 5, 3333)
	buyAsk(cur, t, marketId, 9, 3333)
	if claimEach {
		claimAll()
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	_, claimed := WithdrawFromPool(cross(cur), marketId, false, 3333, math.I64(2), bob())
	paid[1] = math.Add(paid[1], claimed)
	buyAsk(cur, t, marketId, 4, 3333)
	if claimEach {
		claimAll()
	}
	buyAsk(cur, t, marketId, math.ToInt64(AskDepth(marketId, false, 3333)), 3333)
	claimAll()
	checkInvariants(t, marketId)
	return paid
}

// TestClaimTimingDoesNotChangePayouts runs the same sequence on two markets,
// once with claims after every fill and once with claims only at the end.
// Every provider receives the same total either way.
func TestClaimTimingDoesNotChangePayouts(cur realm, t *testing.T) {
	resetRealm()
	often := claimTimingRun(cur, t, newMarket(cur, t, "Orderbook claims often"), true)
	once := claimTimingRun(cur, t, newMarket(cur, t, "Orderbook claims once"), false)
	for i := range often {
		if !often[i].Eq(once[i]) {
			t.Fatalf("provider %d: %s with claims after every fill, %s with one claim",
				i, often[i].String(), once[i].String())
		}
	}
	// The exact shares are 2.70, 3.39 and 1.90; the fractions stay with the
	// positions as carry.
	eqUint(t, "alice total", once[0], 2)
	eqUint(t, "bob total", once[1], 3)
	eqUint(t, "carol total", once[2], 1)
}

// TestIntegralSharesReadExactly covers shares that are whole numbers but do
// not divide the product evenly. A lone provider of three shares sold for one
// unit reads that unit, and providers of three and six shares that lose a
// third read two and four, also after a later deposit folds the fill.
func TestIntegralSharesReadExactly(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook integral shares")
	placeAsk(cur, t, marketId, alice(), 3, 3333)
	eqUint(t, "lone level cost", buyAsk(cur, t, marketId, 3, 3333), 1)
	eqUint(t, "lone provider pending", askPending(marketId, alice(), 3333), 1)
	eqUint(t, "lone provider claim", claimAskAs(cur, marketId, alice(), 3333), 1)

	placeAsk(cur, t, marketId, bob(), 3, 4000)
	placeAsk(cur, t, marketId, carol(), 6, 4000)
	eqUint(t, "third of the level", buyAsk(cur, t, marketId, 3, 4000), 2)
	eqUint(t, "bob withdrawable", askWithdrawable(marketId, bob(), 4000), 2)
	eqUint(t, "carol withdrawable", askWithdrawable(marketId, carol(), 4000), 4)
	eqUint(t, "carol pending", askPending(marketId, carol(), 4000), 1)
	placeAsk(cur, t, marketId, erin(), 1, 4000)
	eqUint(t, "bob withdrawable after a deposit", askWithdrawable(marketId, bob(), 4000), 2)
	eqUint(t, "carol withdrawable after a deposit", askWithdrawable(marketId, carol(), 4000), 4)

	// The other seven shares sell for three units in proportion to two, four
	// and one shares, so bob, carol and erin earn 1.52, 3.05 and 0.43 in all.
	eqUint(t, "rest of the level", buyAsk(cur, t, marketId, 7, 4000), 3)
	eqUint(t, "bob claim", claimAskAs(cur, marketId, bob(), 4000), 1)
	eqUint(t, "carol claim", claimAskAs(cur, marketId, carol(), 4000), 3)
	eqUint(t, "erin claim", claimAskAs(cur, marketId, erin(), 4000), 0)
	checkInvariants(t, marketId)
}

// TestMigrationAcrossCycles moves positions between two levels while both go
// through fills and refills. A migration out of a refilled level takes only
// the mover's own shares, and its payout follows it.
func TestMigrationAcrossCycles(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook migration cycles")
	placeAsk(cur, t, marketId, alice(), 40, 4000)
	eqUint(t, "first cycle at 4000", buyAsk(cur, t, marketId, 40, 4000), 16)
	placeAsk(cur, t, marketId, bob(), 20, 4000)
	placeAsk(cur, t, marketId, carol(), 30, 4000)
	eqUint(t, "second cycle fill", buyAsk(cur, t, marketId, 25, 4000), 10)

	// Bob moves ten of his shares to 6000 and takes his proceeds along.
	testing.SetRealm(testing.NewUserRealm(bob()))
	migrated, claimed := MigrateAskPosition(cross(cur), marketId, false, 4000, 6000, math.I64(10), bob())
	eqUint(t, "bob migrated", migrated, 10)
	eqUint(t, "bob proceeds", claimed, 4)
	eqUint(t, "bob left at 4000", askWithdrawable(marketId, bob(), 4000), 0)
	eqUint(t, "carol left at 4000", askWithdrawable(marketId, carol(), 4000), 15)
	eqUint(t, "depth at 6000", AskDepth(marketId, false, 6000), 10)

	// Alice's dormant position cannot migrate shares it no longer holds.
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "migrate a dormant position", "no shares to withdraw", func() {
		MigrateAskPosition(cross(cur), marketId, false, 4000, 6000, uint256.Zero(), alice())
	})

	eqUint(t, "fill at 6000", buyAsk(cur, t, marketId, 10, 6000), 6)
	placeAsk(cur, t, marketId, erin(), 10, 6000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	migrated, claimed = MigrateAskPosition(cross(cur), marketId, false, 4000, 6000, uint256.Zero(), carol())
	eqUint(t, "carol migrated", migrated, 15)
	eqUint(t, "carol proceeds", claimed, 6)
	eqUint(t, "depth left at 4000", AskDepth(marketId, false, 4000), 0)
	eqUint(t, "fill at 6000 after the refill", buyAsk(cur, t, marketId, 25, 6000), 15)

	eqUint(t, "alice claim", claimAskAs(cur, marketId, alice(), 4000), 16)
	eqUint(t, "bob claim at 6000", claimAskAs(cur, marketId, bob(), 6000), 6)
	eqUint(t, "carol claim at 6000", claimAskAs(cur, marketId, carol(), 6000), 9)
	eqUint(t, "erin claim at 6000", claimAskAs(cur, marketId, erin(), 6000), 6)
	eqUint(t, "owed", OwedOf(marketId), 0)
	checkInvariants(t, marketId)
}

// parityBook places the same asks and bids on a new market: NO asks at 4000
// from alice and bob and at 5000 from carol, YES bids at 5000 from alice and
// bob and at 4000 from carol.
var parityBook = func(cur realm, t *testing.T, desc string) string {
	marketId := newMarket(cur, t, desc)
	placeAsk(cur, t, marketId, alice(), 10, 4000)
	placeAsk(cur, t, marketId, bob(), 5, 4000)
	placeAsk(cur, t, marketId, carol(), 10, 5000)
	placeBid(cur, t, marketId, alice(), 10, 5000)
	placeBid(cur, t, marketId, bob(), 20, 5000)
	placeBid(cur, t, marketId, carol(), 20, 4000)
	return marketId
}

// samePosition checks that a provider reads the same position on two markets.
func samePosition(t *testing.T, label string, a, b [4]*uint256.Uint) {
	t.Helper()
	for i := 0; i < 4; i++ {
		if !a[i].Eq(b[i]) {
			t.Fatalf("%s value %d: %s direct, %s swept", label, i, a[i].String(), b[i].String())
		}
	}
}

func askView(marketId string, who address, priceBps int64) [4]*uint256.Uint {
	s, w, p, d := AskPositionOf(marketId, false, priceBps, who)
	return [4]*uint256.Uint{s, w, p, d}
}

func bidView(marketId string, who address, priceBps int64) [4]*uint256.Uint {
	s, w, p, d := BidPositionOf(marketId, true, priceBps, who)
	return [4]*uint256.Uint{s, w, p, d}
}

// TestDirectAndSweepFillsMatch fills two identical books, one level at a time
// with FillAsk and SellToBid and in one pass with SweepAsks and SweepBids.
// Every provider, every level and the market obligation read the same.
func TestDirectAndSweepFillsMatch(cur realm, t *testing.T) {
	resetRealm()
	direct := parityBook(cur, t, "Orderbook direct fills")
	swept := parityBook(cur, t, "Orderbook swept fills")

	eqUint(t, "direct ask fill at 4000", buyAsk(cur, t, direct, 15, 4000), 6)
	eqUint(t, "direct ask fill at 5000", buyAsk(cur, t, direct, 4, 5000), 2)
	testing.SetRealm(testing.NewUserRealm(dave()))
	fundBook(8)
	bought, used, levels := SweepAsks(cross(cur), swept, false, 8, 5000, 0, dave(), dave(), 0)
	eqUint(t, "swept shares", bought, 19)
	eqUint(t, "swept collateral", used, 8)
	if levels != 2 {
		t.Fatalf("ask levels swept: %d", levels)
	}

	eqUint(t, "direct sale at 5000", sellBid(cur, t, direct, 60, 5000), 30)
	eqUint(t, "direct sale at 4000", sellBid(cur, t, direct, 10, 4000), 4)
	testing.SetRealm(testing.NewUserRealm(dave()))
	splitTo(cross(cur), t, swept, 70, dave())
	testing.SetRealm(testing.NewUserRealm(dave()))
	got, sold, levels := SweepBids(cross(cur), swept, true, math.I64(70), 4000, uint256.Zero(), dave(), 0)
	eqUint(t, "swept sale collateral", got, 34)
	eqUint(t, "swept sale shares", sold, 70)
	if levels != 2 {
		t.Fatalf("bid levels swept: %d", levels)
	}

	for _, who := range []address{alice(), bob(), carol()} {
		for _, price := range []int64{4000, 5000} {
			samePosition(t, "ask", askView(direct, who, price), askView(swept, who, price))
			samePosition(t, "bid", bidView(direct, who, price), bidView(swept, who, price))
		}
	}
	for _, price := range []int64{4000, 5000} {
		d0, d1, d2 := AskInfo(direct, false, price)
		s0, s1, s2 := AskInfo(swept, false, price)
		samePosition(t, "ask level", [4]*uint256.Uint{d0, d1, d2, uint256.Zero()},
			[4]*uint256.Uint{s0, s1, s2, uint256.Zero()})
		d0, d1, d2 = BidInfo(direct, true, price)
		s0, s1, s2 = BidInfo(swept, true, price)
		samePosition(t, "bid level", [4]*uint256.Uint{d0, d1, d2, uint256.Zero()},
			[4]*uint256.Uint{s0, s1, s2, uint256.Zero()})
	}
	if !OwedOf(direct).Eq(OwedOf(swept)) {
		t.Fatalf("owed: %s direct, %s swept", OwedOf(direct).String(), OwedOf(swept).String())
	}
	eqUint(t, "carol pending at 5000", askPending(swept, carol(), 5000), 2)
	checkInvariants(t, direct)
	checkInvariants(t, swept)
}

// TestFoldNeverLowersAGain replays deposits, near-complete fills, a
// withdrawal and claims that rescale the product six times, on the level
// accounting alone, and checks after every step that no position's gain is
// below what it was already credited. A position from an earlier scale once
// read the open segment with a different rounding than the fold that later
// closed it, which could lower its gain by a fine unit and make its next
// credit abort.
func TestFoldNeverLowersAGain(cur realm, t *testing.T) {
	resetRealm()
	a := newLevelAccount("fold")
	positions := []*position{newPosition(), newPosition(), newPosition()}
	steps := []struct {
		op   string
		who  int
		x, y string
	}{
		{"deposit", 0, "473886862117290651", ""},
		{"fill", 0, "465843606677760656", "65831153253159314"},
		{"fill", 0, "8043255439529993", "2179882022392903"},
		{"deposit", 1, "780632046375070520", ""},
		{"fill", 0, "637178836117666393", "1208596192079225317"},
		{"deposit", 0, "457912557355369737", ""},
		{"fill", 0, "601365767612773865", "1591279219637921178"},
		{"deposit", 0, "216450870918529483", ""},
		{"deposit", 1, "943214181142840901", ""},
		{"deposit", 0, "823194069991849988", ""},
		{"fill", 0, "1982859122053220370", "3033877443055568480"},
		{"fill", 0, "2", "6"},
		{"deposit", 2, "731161941072111530", ""},
		{"deposit", 1, "386419294597808241", ""},
		{"withdraw", 1, "206715476507919681", ""},
		{"fill", 0, "186854892260881218", "459524372694685210"},
		{"claim", 0, "", ""},
		{"deposit", 2, "178568370154710565", ""},
	}
	for n, s := range steps {
		switch s.op {
		case "deposit":
			a.deposit(positions[s.who], math.ParseDecimal(s.x))
		case "fill":
			a.fill(math.ParseDecimal(s.x), math.ParseDecimal(s.y))
		case "withdraw":
			a.withdraw(positions[s.who], math.ParseDecimal(s.x), "shares")
		case "claim":
			a.claim(positions[s.who])
		}
		for i, u := range positions {
			if u.Amount.IsZero() {
				continue
			}
			g := uint256.Zero()
			if u.Cycle == a.Cycle {
				g = a.Live.gain(u, a.Inventory)
			} else {
				g = a.endedOf(u).Final.gain(u, uint256.Zero())
			}
			if g.Lt(u.Taken) {
				t.Fatalf("step %d: position %d gain %s below its credited %s", n, i, g.String(),
					u.Taken.String())
			}
		}
	}
	if a.Live.Scale != 6 {
		t.Fatalf("the replay reached scale %d, want 6", a.Live.Scale)
	}
}

// netZeroRun plays one review case on a new market. Alice and carol place one
// and two shares at 9500, where n shares cost n units, and a fill takes one
// share. With bobAction 1 bob then places a share and takes it back, with 2 he
// places a share and keeps it. A last fill empties the level, and the run
// returns what alice, carol and bob can claim.
var netZeroRun = func(cur realm, t *testing.T, desc string, bobAction int) [3]*uint256.Uint {
	marketId := newMarket(cur, t, desc)
	placeAsk(cur, t, marketId, alice(), 1, 9500)
	placeAsk(cur, t, marketId, carol(), 2, 9500)
	eqUint(t, "first fill", buyAsk(cur, t, marketId, 1, 9500), 1)
	if bobAction > 0 {
		placeAsk(cur, t, marketId, bob(), 1, 9500)
	}
	if bobAction == 1 {
		testing.SetRealm(testing.NewUserRealm(bob()))
		withdrawn, _ := WithdrawFromPool(cross(cur), marketId, false, 9500, uint256.Zero(), bob())
		eqUint(t, "bob takes his share back", withdrawn, 1)
	}
	rest := math.ToInt64(AskDepth(marketId, false, 9500))
	eqUint(t, "last fill", buyAsk(cur, t, marketId, rest, 9500), rest)
	checkInvariants(t, marketId)
	return [3]*uint256.Uint{askPending(marketId, alice(), 9500), askPending(marketId, carol(), 9500),
		askPending(marketId, bob(), 9500)}
}

// TestNetZeroChangesKeepPassiveShares checks that alice and carol, who hold a
// third and two thirds of a level throughout, read exactly one and two units,
// whether bob does nothing, places and withdraws a share between the fills,
// or places a share and keeps it until the last fill.
func TestNetZeroChangesKeepPassiveShares(cur realm, t *testing.T) {
	resetRealm()
	for action, want := range [][3]int64{{1, 2, 0}, {1, 2, 0}, {1, 2, 1}} {
		got := netZeroRun(cur, t, "Orderbook net zero "+strconv.Itoa(action), action)
		eqUint(t, "alice pending", got[0], want[0])
		eqUint(t, "carol pending", got[1], want[1])
		eqUint(t, "bob pending", got[2], want[2])
	}
}

// TestTopUpKeepsWholeShares adds to a position between two fills. Alice holds
// two thirds of a share and tops up two, carol holds one and a third, and a
// fill of one share out of four leaves alice exactly two and carol one.
func TestTopUpKeepsWholeShares(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook top up")
	placeAsk(cur, t, marketId, alice(), 1, 9500)
	placeAsk(cur, t, marketId, carol(), 2, 9500)
	eqUint(t, "first fill", buyAsk(cur, t, marketId, 1, 9500), 1)
	placeAsk(cur, t, marketId, alice(), 2, 9500)
	eqUint(t, "second fill", buyAsk(cur, t, marketId, 1, 9500), 1)
	eqUint(t, "alice withdrawable", askWithdrawable(marketId, alice(), 9500), 2)
	eqUint(t, "carol withdrawable", askWithdrawable(marketId, carol(), 9500), 1)
	eqUint(t, "alice pending", askPending(marketId, alice(), 9500), 1)
	eqUint(t, "carol pending", askPending(marketId, carol(), 9500), 1)
	for _, who := range []address{alice(), carol()} {
		testing.SetRealm(testing.NewUserRealm(who))
		WithdrawFromPool(cross(cur), marketId, false, 9500, uint256.Zero(), who)
	}
	eqUint(t, "depth after both withdrawals", AskDepth(marketId, false, 9500), 0)
	a := existingAskPool(marketId, false, 9500).Account
	eqUint(t, "no shares reserved", a.ReservedInventory, 0)
	checkInvariants(t, marketId)
}

// TestBidNetZeroChangeKeepsShares is the bid side of the net-zero case: alice
// and carol bid one and two units at 9500, a sale takes one unit, bob bids one
// unit and takes it back, and a sale takes the rest. Alice and carol acquire
// exactly one and two shares.
func TestBidNetZeroChangeKeepsShares(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook bid net zero")
	placeBid(cur, t, marketId, alice(), 1, 9500)
	placeBid(cur, t, marketId, carol(), 2, 9500)
	eqUint(t, "first sale", sellBid(cur, t, marketId, 1, 9500), 1)
	placeBid(cur, t, marketId, bob(), 1, 9500)
	testing.SetRealm(testing.NewUserRealm(bob()))
	withdrawn, _ := WithdrawFromBidPool(cross(cur), marketId, true, 9500, uint256.Zero(), bob())
	eqUint(t, "bob takes his unit back", withdrawn, 1)
	eqUint(t, "second sale", sellBid(cur, t, marketId, 2, 9500), 2)
	eqUint(t, "alice shares", bidPending(marketId, alice(), 9500), 1)
	eqUint(t, "carol shares", bidPending(marketId, carol(), 9500), 2)
	eqUint(t, "bob shares", bidPending(marketId, bob(), 9500), 0)
	checkInvariants(t, marketId)
}

// panicsWith checks that fn panics with a message that contains want. It is
// for calls inside this realm, where recover sees the panic; a call across a
// realm boundary needs mustAbortWith.
func panicsWith(t *testing.T, label, want string, fn func()) {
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

// TestViewsMatchActionsOnTheAccount runs a review case on the level accounting
// alone: bob deposits four and alice two, a fill takes two for one unit, alice
// withdraws everything and deposits five, and a fill takes five for four
// units. Bob's view shows one whole unit to withdraw and two to claim, an exit
// is refused while he can withdraw, and the withdrawal and the claim pay
// exactly what the view showed.
func TestViewsMatchActionsOnTheAccount(cur realm, t *testing.T) {
	resetRealm()
	a := newLevelAccount("views")
	bobPos, alicePos := newPosition(), newPosition()
	a.deposit(bobPos, math.I64(4))
	a.deposit(alicePos, math.I64(2))
	a.fill(math.I64(2), math.I64(1))
	eqUint(t, "alice withdraws all", a.withdraw(alicePos, uint256.Zero(), "shares"), 1)
	a.deposit(alicePos, math.I64(5))
	a.fill(math.I64(5), math.I64(4))

	eqUint(t, "bob withdrawable", a.withdrawable(bobPos), 1)
	eqUint(t, "bob pending", a.pending(bobPos), 2)
	panicsWith(t, "exit with a whole unit to withdraw", "still holds shares", func() {
		a.exit(bobPos, "shares")
	})
	eqUint(t, "bob withdraws all", a.withdraw(bobPos, uint256.Zero(), "shares"), 1)
	eqUint(t, "bob claims", a.claim(bobPos), 2)
}

// TestAccountMatchesExactReference replays, on the level accounting alone, a
// sequence of deposits, fills, withdrawals, exits and claims generated with an
// exact rational model of the pro-rata rules. After every step each of three
// positions must read the whole units it can withdraw and claim under exact
// arithmetic, and every withdrawal, exit and claim must pay exactly that.
// The sequence fills the level empty once and refills it.
func TestAccountMatchesExactReference(cur realm, t *testing.T) {
	resetRealm()
	a := newLevelAccount("reference")
	positions := []*position{newPosition(), newPosition(), newPosition()}
	steps := []struct {
		op     string
		who    int
		amount int64
		extra  int64 // the payout of a fill, or what a withdrawal, exit or claim pays
		want   [6]int64
	}{
		{"deposit", 0, 6, 0, [6]int64{6, 0, 0, 0, 0, 0}},
		{"withdraw", 0, 3, 3, [6]int64{3, 0, 0, 0, 0, 0}},
		{"fill", 0, 3, 6, [6]int64{0, 6, 0, 0, 0, 0}},
		{"claim", 0, 0, 6, [6]int64{0, 0, 0, 0, 0, 0}},
		{"claim", 2, 0, 0, [6]int64{0, 0, 0, 0, 0, 0}},
		{"claim", 2, 0, 0, [6]int64{0, 0, 0, 0, 0, 0}},
		{"claim", 2, 0, 0, [6]int64{0, 0, 0, 0, 0, 0}},
		{"claim", 2, 0, 0, [6]int64{0, 0, 0, 0, 0, 0}},
		{"deposit", 2, 1, 0, [6]int64{0, 0, 0, 0, 1, 0}},
		{"fill", 0, 1, 2, [6]int64{0, 0, 0, 0, 0, 2}},
		{"claim", 1, 0, 0, [6]int64{0, 0, 0, 0, 0, 2}},
		{"deposit", 2, 3, 0, [6]int64{0, 0, 0, 0, 3, 2}},
		{"deposit", 0, 3, 0, [6]int64{3, 0, 0, 0, 3, 2}},
		{"deposit", 1, 9, 0, [6]int64{3, 0, 9, 0, 3, 2}},
		{"fill", 0, 9, 6, [6]int64{1, 1, 3, 3, 1, 3}},
		{"claim", 1, 0, 3, [6]int64{1, 1, 3, 0, 1, 3}},
		{"fill", 0, 6, 6, [6]int64{0, 2, 0, 4, 0, 4}},
		{"exit", 2, 0, 4, [6]int64{0, 2, 0, 4, 0, 0}},
		{"deposit", 1, 7, 0, [6]int64{0, 2, 7, 4, 0, 0}},
		{"claim", 2, 0, 0, [6]int64{0, 2, 7, 4, 0, 0}},
		{"fill", 0, 4, 6, [6]int64{0, 2, 3, 10, 0, 0}},
		{"claim", 2, 0, 0, [6]int64{0, 2, 3, 10, 0, 0}},
		{"fill", 0, 3, 6, [6]int64{0, 2, 0, 16, 0, 0}},
		{"exit", 1, 0, 16, [6]int64{0, 2, 0, 0, 0, 0}},
	}
	for n, s := range steps {
		u := positions[s.who]
		switch s.op {
		case "deposit":
			a.deposit(u, math.I64(s.amount))
		case "fill":
			a.fill(math.I64(s.amount), math.I64(s.extra))
		case "withdraw":
			eqUint(t, "withdrawal at step "+strconv.Itoa(n), a.withdraw(u, math.I64(s.amount), "shares"), s.extra)
		case "exit":
			eqUint(t, "exit at step "+strconv.Itoa(n), a.exit(u, "shares"), s.extra)
		case "claim":
			eqUint(t, "claim at step "+strconv.Itoa(n), a.claim(u), s.extra)
		}
		for i, p := range positions {
			label := "step " + strconv.Itoa(n) + " position " + strconv.Itoa(i)
			eqUint(t, label+" withdrawable", a.withdrawable(p), s.want[2*i])
			eqUint(t, label+" pending", a.pending(p), s.want[2*i+1])
		}
	}
	if a.Cycle < 2 {
		t.Fatalf("the sequence stayed in cycle %d", a.Cycle)
	}
}

// TestManyScalesKeepPreviewAndActionEqual runs a long history on the level
// accounting alone. In forty rounds a fill takes all but one unit and alice
// tops the level back up to a thousand, which rescales the product thirteen
// times; bob joins in round four and carol in round twenty-one, so their
// snapshots lie many scales back. Alice's withdrawal of everything ends the
// cycle under bob and carol, whose holdings have rounded to nothing, and a
// last fill ends alice's next cycle. Every view must equal what the following
// action pays, and the cycle records must be gone once all have claimed.
func TestManyScalesKeepPreviewAndActionEqual(cur realm, t *testing.T) {
	resetRealm()
	a := newLevelAccount("many-scales")
	alicePos, bobPos, carolPos := newPosition(), newPosition(), newPosition()
	a.deposit(alicePos, math.I64(1000))
	for round := 0; round < 40; round++ {
		a.fill(math.Sub(a.Inventory, uint256.One()), math.I64(500))
		a.deposit(alicePos, math.I64(999))
		if round == 3 {
			a.deposit(bobPos, math.I64(1000))
		}
		if round == 20 {
			a.deposit(carolPos, math.I64(1000))
		}
	}
	if a.Live.Scale != 13 {
		t.Fatalf("scale after forty rounds: %d", a.Live.Scale)
	}
	eqUint(t, "bob withdrawable", a.withdrawable(bobPos), 0)
	eqUint(t, "bob pending", a.pending(bobPos), 250)
	eqUint(t, "carol pending", a.pending(carolPos), 250)

	eqUint(t, "alice withdrawable", a.withdrawable(alicePos), 1000)
	eqUint(t, "alice pending", a.pending(alicePos), 19499)
	eqUint(t, "alice withdraws all", a.withdraw(alicePos, uint256.Zero(), "shares"), 1000)
	eqUint(t, "alice claims", a.claim(alicePos), 19499)
	if !a.dormant(bobPos) || !a.dormant(carolPos) {
		t.Fatal("bob and carol should be dormant after the last whole unit left")
	}
	eqUint(t, "dormant bob pending", a.pending(bobPos), 250)

	a.deposit(alicePos, math.I64(1000))
	a.fill(math.I64(1000), math.I64(700))
	for i, u := range []*position{alicePos, bobPos, carolPos} {
		want := a.pending(u)
		eqUint(t, "claim of position "+strconv.Itoa(i), a.claim(u), math.ToInt64(want))
	}
	eqUint(t, "alice paid", alicePos.Paid, 20199)
	eqUint(t, "earned", a.Earned, 20700)
	eqUint(t, "claimed", a.Claimed, 20699)
	if ended.Size() != 0 {
		t.Fatalf("%d ended cycle records remain", ended.Size())
	}
}

// TestCutoffKeepsExactShareAtOneBps replays a review case on the level
// accounting alone: a bid level at 1 bps, where a fill of q units of
// collateral buys 10000*q shares. When the last fill ends the cycle, carol's
// snapshot lies four scales back. Her exact payout of 6778776700000 shares
// must read whole, as must the other two; a read of only three scales lost
// one share.
func TestCutoffKeepsExactShareAtOneBps(cur realm, t *testing.T) {
	resetRealm()
	a := newLevelAccount("cutoff")
	davePos, carolPos, erinPos := newPosition(), newPosition(), newPosition()
	fill := func(q int64) {
		a.fill(math.I64(q), math.Mul(math.I64(q), math.I64(10_000)))
	}
	a.deposit(davePos, math.I64(862500142))
	fill(862500141)
	a.deposit(carolPos, math.I64(677877670))
	a.deposit(erinPos, math.I64(147492918))
	fill(825370586)
	a.deposit(davePos, math.I64(803057764))
	fill(803057764)
	a.deposit(erinPos, math.I64(881388620))
	fill(881388618)
	a.deposit(davePos, math.I64(5018))
	fill(5019)
	a.deposit(erinPos, math.I64(506))
	fill(510)

	if !a.dormant(carolPos) {
		t.Fatal("carol should read from the ended cycle")
	}
	if gap := a.endedOf(carolPos).Final.view(uint256.Zero()).scale - carolPos.Scale; gap != 4 {
		t.Fatalf("carol's snapshot is %d scales back, want 4", gap)
	}
	eqUint(t, "carol pending", a.pending(carolPos), 6778776700000)
	eqUint(t, "dave pending", a.pending(davePos), 16655629240000)
	eqUint(t, "erin pending", a.pending(erinPos), 10288820440000)
	eqUint(t, "carol claim", a.claim(carolPos), 6778776700000)
	eqUint(t, "dave claim", a.claim(davePos), 16655629240000)
	eqUint(t, "erin claim", a.claim(erinPos), 10288820440000)
}
