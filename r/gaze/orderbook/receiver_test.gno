package orderbook

import (
	"chain"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// TestInvalidDestinationsAbortBeforeAnythingMoves covers the destination of
// every entry: the to of each one and the refundTo of SweepAsks. A MsgCall
// passes them as strings that nothing checks, so a typo, or the upper case
// spelling of the caller's own address, which address.IsValid accepts, would
// receive shares, collateral or a position that nobody can use. Each call
// aborts with the receiver check, which runs before the call moves anything:
// the paid calls are funded, and afterwards Alice's balances and positions and
// the collateral of the book are as they were. A canonical destination still
// receives, and an empty one still means the caller.
func TestInvalidDestinationsAbortBeforeAnythingMoves(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook invalid destinations")
	noId := sideId(marketId, false)

	// Alice sells NO at 50 percent and bids for YES at 40 percent. Bob trades
	// with both levels, so each of her positions has a payout to claim.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(100)
	MintAndPool(cross(cur), marketId, 100, true, 5000, alice())
	fundBook(40)
	CreateBidPool(cross(cur), marketId, 40, true, 4000, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(10)
	FillAsk(cross(cur), marketId, false, 5000, 20, 0, bob(), 0)
	splitTo(cross(cur), t, marketId, 20, bob())
	SellToBid(cross(cur), marketId, true, 4000, 20, 0, bob(), 0)

	holdings := func() string {
		askUnits, askOut, askDue, askPaid := AskPositionOf(marketId, false, 5000, alice())
		bidUnits, bidOut, bidDue, bidPaid := BidPositionOf(marketId, true, 4000, alice())
		return strings.Join([]string{math.FormatI64(coinOf(alice())),
			shares.BalanceOf(alice(), marketId).String(), shares.BalanceOf(alice(), noId).String(),
			askUnits.String(), askOut.String(), askDue.String(), askPaid.String(),
			bidUnits.String(), bidOut.String(), bidDue.String(), bidPaid.String(),
			OwedOf(marketId).String()}, " ")
	}
	before, bookBefore, funded := holdings(), bookBalance(), int64(0)
	fillCost := math.ToInt64(QuoteFillAsk(marketId, false, 5000, 10))
	entries := []struct {
		name string
		pay  int64
		call func(to address)
	}{
		{"MintAndPool", 10, func(to address) { MintAndPool(cross(cur), marketId, 10, true, 5000, to) }},
		{"DepositShares", 0, func(to address) { DepositShares(cross(cur), marketId, true, 10, 6000, to) }},
		{"FillAsk", fillCost, func(to address) { FillAsk(cross(cur), marketId, false, 5000, 10, 0, to, 0) }},
		{"ClaimProceeds", 0, func(to address) { ClaimProceeds(cross(cur), marketId, false, 5000, to) }},
		{"WithdrawFromPool", 0, func(to address) {
			WithdrawFromPool(cross(cur), marketId, false, 5000, 10, to)
		}},
		{"ExitDepletedAskPool", 0, func(to address) {
			ExitDepletedAskPool(cross(cur), marketId, false, 5000, to)
		}},
		{"MigrateAskPosition", 0, func(to address) {
			MigrateAskPosition(cross(cur), marketId, false, 5000, 6000, 10, to)
		}},
		{"CreateBidPool", 10, func(to address) { CreateBidPool(cross(cur), marketId, 10, true, 4000, to) }},
		{"SellToBid", 0, func(to address) { SellToBid(cross(cur), marketId, true, 4000, 10, 0, to, 0) }},
		{"ClaimBidShares", 0, func(to address) { ClaimBidShares(cross(cur), marketId, true, 4000, to) }},
		{"WithdrawFromBidPool", 0, func(to address) {
			WithdrawFromBidPool(cross(cur), marketId, true, 4000, 10, to)
		}},
		{"ExitDepletedBidPool", 0, func(to address) {
			ExitDepletedBidPool(cross(cur), marketId, true, 4000, to)
		}},
		{"MigrateBidPosition", 0, func(to address) {
			MigrateBidPosition(cross(cur), marketId, true, 4000, 3000, 10, to)
		}},
		{"SweepAsks to", 10, func(to address) {
			SweepAsks(cross(cur), marketId, false, 10, 5000, 0, to, alice(), 0)
		}},
		{"SweepAsks refundTo", 10, func(to address) {
			SweepAsks(cross(cur), marketId, false, 10, 5000, 0, alice(), to, 0)
		}},
		{"SweepBids", 0, func(to address) { SweepBids(cross(cur), marketId, true, 10, 4000, 0, to, 0) }},
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	for _, bad := range []address{"g1typo", address(strings.ToUpper(alice().String()))} {
		for _, e := range entries {
			testing.SetOriginSend(chain.NewCoins())
			if e.pay > 0 {
				fundBook(e.pay)
				funded += e.pay
			}
			mustAbortWith(t, e.name+" to "+bad.String(), "VALIDATION invalid receiver address", func() {
				e.call(bad)
			})
		}
	}
	testing.SetOriginSend(chain.NewCoins())
	if got := holdings(); got != before {
		t.Fatalf("a refused destination moved something: %s, was %s", got, before)
	}
	if got := bookBalance() - bookBefore; got != funded {
		t.Fatalf("the book gained %d from %d of refused payments", got, funded)
	}

	// Carol receives the shares of a sweep and the refund goes to the caller.
	// Then Carol receives Alice's proceeds.
	aliceCoins, carolCoins := coinOf(alice()), coinOf(carol())
	fundBook(50)
	bought, used, _ := SweepAsks(cross(cur), marketId, false, 50, 5000, 0, carol(), address(""), 0)
	testing.SetOriginSend(chain.NewCoins())
	eqUint(t, "shares bought", bought, 80)
	eqUint(t, "collateral used", used, 40)
	eqUint(t, "carol's shares", shares.BalanceOf(carol(), noId), 80)
	if got := coinOf(alice()) - aliceCoins; got != 10 {
		t.Fatalf("refund to the caller: got %d, want 10", got)
	}
	eqUint(t, "proceeds", ClaimProceeds(cross(cur), marketId, false, 5000, carol()), 50)
	if got := coinOf(carol()) - carolCoins; got != 50 {
		t.Fatalf("carol received %d, want 50", got)
	}
	checkInvariants(t, marketId)
}
