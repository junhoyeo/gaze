package orderbook

import (
	"testing"

	"gno.land/p/gauge/math"
)

// The first invoice is shared in sevenths. Bob earns 5/7 of two coins
// and then (20/7)/5 of the third. Neither component is a whole coin.
func TestProviderShareAcrossRoundedAsks(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Sevenths across ask invoices")
	placeAsk(cur, t, marketId, bob(), 5, 3500)
	placeAsk(cur, t, marketId, alice(), 2, 3500)
	eqUint(t, "three shares", buyAsk(cur, t, marketId, 3, 3500), 2)
	placeAsk(cur, t, marketId, carol(), 1, 3500)
	eqUint(t, "next five shares", buyAsk(cur, t, marketId, 5, 3500), 1)
	eqUint(t, "preview", askPending(marketId, bob(), 3500), 2)
	eqUint(t, "paid", claimAskAs(cur, marketId, bob(), 3500), 2)
	eqUint(t, "other providers' fractions", OwedOf(marketId), 1)
	checkInvariants(t, marketId)
}

// Each coin buys ten shares. The first two bidders' payouts are exact
// multiples of ten, even though their shares of the first fill are not.
func TestProviderSharesAcrossBidInvoices(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Sevenths across bid invoices")
	placeBid(cur, t, marketId, bob(), 5, 1000)
	placeBid(cur, t, marketId, alice(), 2, 1000)
	eqUint(t, "first payment", sellBid(cur, t, marketId, 30, 1000), 3)
	placeBid(cur, t, marketId, carol(), 1, 1000)
	eqUint(t, "final payment", sellBid(cur, t, marketId, 50, 1000), 5)
	for i, owner := range []address{carol(), alice(), bob()} {
		want := []int64{10, 20, 50}[i]
		eqUint(t, "preview", bidPending(marketId, owner, 1000), want)
		eqUint(t, "received", claimBidAs(cur, marketId, owner, 1000), want)
	}
	checkInvariants(t, marketId)
}

// The reference computes the invoice from the cumulative quantity, whereas
// the level keeps only a bounded remainder. Zero increments are never executed.
func TestInvoiceSplitsUseOneRoundingPerCycle(t *testing.T) {
	for _, price := range []int64{1, 37, 2500, 3333, 5000, 8751, 9999} {
		var bought, sold, charged, paid, credit, unpaid int64
		for _, size := range []int64{1, 10_001, 5, 21, 111, 3, 7, 1, 10_000, 9_999} {
			ask, nextCredit := askInvoice(math.I64(size), price, credit)
			if !ask.IsZero() {
				charged += math.ToInt64(ask)
				bought += size
				credit = nextCredit
			}
			bid, nextUnpaid := bidInvoice(math.I64(size), price, unpaid)
			if !bid.IsZero() {
				paid += math.ToInt64(bid)
				sold += size
				unpaid = nextUnpaid
			}
			if charged != (bought*price+Bps-1)/Bps || credit != charged*Bps-bought*price ||
				paid != sold*price/Bps || unpaid != sold*price-paid*Bps {
				t.Fatalf("inconsistent cumulative invoices at %d bps after lot %d", price, size)
			}
		}
	}
}

func TestSweepLotsRespectBothInvoiceLimits(t *testing.T) {
	for _, price := range []int64{1, 3001, 5000, 9999} {
		for _, carry := range []int64{0, 99, 9999} {
			for _, depth := range []int64{1, 7, 50_000} {
				for _, remaining := range []int64{1, 3, 80_000} {
					a, c, _ := askLot(math.I64(depth), math.I64(remaining), price, carry)
					q, cost := math.ToInt64(a), math.ToInt64(c)
					if q > depth || cost > remaining || (q == 0) != (cost == 0) ||
						cost != (q*price+Bps-1-carry)/Bps ||
						(q < depth && depth*price > carry && (q+1)*price <= remaining*Bps+carry) {
						t.Fatalf("incorrect ask lot: p=%d carry=%d depth=%d budget=%d", price, carry, depth, remaining)
					}
					b, d, _ := bidLot(math.I64(depth), math.I64(remaining), price, carry)
					q, cost = math.ToInt64(b), math.ToInt64(d)
					if q > remaining || cost > depth || (q == 0) != (cost == 0) ||
						cost != (q*price+carry)/Bps || (cost == depth && ((q-1)*price+carry)/Bps >= depth) ||
						(cost < depth && q < remaining && remaining*price+carry >= Bps) {
						t.Fatalf("incorrect bid lot: p=%d carry=%d depth=%d offered=%d", price, carry, depth, remaining)
					}
				}
			}
		}
	}
}

func TestAskCarryFollowsTheCycleAcrossDirectAndSweepFills(cur realm, t *testing.T) {
	resetRealm()
	id := newMarket(cur, t, "Cumulative ask invoices")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(5)
	MintAndPool(cross(cur), id, 5, true, 4000, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(1)
	FillAsk(cross(cur), id, false, 4000, 1, 1, bob(), 0)
	// The first share was worth 0.4; the extra 0.6 covers one more share
	// but the book never executes a zero-price transfer.
	eqUint(t, "cannot fill a free share", QuoteFillAsk(id, false, 4000, 1), 0)
	mustAbortWith(t, "free share", "collateral is zero", func() {
		FillAsk(cross(cur), id, false, 4000, 1, 1, bob(), 0)
	})
	testing.SetRealm(testing.NewUserRealm(carol()))
	q, c := QuoteAskLevel(id, false, 4000, math.I64(1))
	eqUint(t, "quoted remaining shares", q, 4)
	eqUint(t, "quoted cash", c, 1)
	eqUint(t, "quote did not advance the level", QuoteFillAsk(id, false, 4000, 4), 1)
	fundBook(1)
	got, used, _ := SweepAsks(cross(cur), id, false, 1, 4000, 4, carol(), carol(), 0)
	eqUint(t, "remaining shares", got, 4)
	eqUint(t, "total spent", math.Add(used, math.I64(1)), 2)
	eqUint(t, "total owed", OwedOf(id), 2)
	checkInvariants(t, id)
}

func TestAskCreditDoesNotAdvertiseOrGiveAwayTheRemainder(cur realm, t *testing.T) {
	resetRealm()
	id := newMarket(cur, t, "Ask below the next paid lot")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(2)
	MintAndPool(cross(cur), id, 2, true, 4000, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(1)
	FillAsk(cross(cur), id, false, 4000, 1, 1, bob(), 0)
	price, _ := BestAsk(id, false)
	if price != 0 || !AskDepth(id, false, 4000).IsZero() {
		t.Fatal("a level with no paid lot was advertised")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	returned, _ := WithdrawFromPool(cross(cur), id, false, 4000, math.I64(1), alice())
	eqUint(t, "can cancel the remainder", returned, 1)
	DepositShares(cross(cur), id, false, math.I64(1), 4000, alice())
	eqUint(t, "new cycle opens without credit", QuoteFillAsk(id, false, 4000, 1), 1)
	eqUint(t, "level visible again", AskDepth(id, false, 4000), 1)
	checkInvariants(t, id)
}

func TestBidRemainderAcrossDirectSaleAndSweep(cur realm, t *testing.T) {
	resetRealm()
	id := newMarket(cur, t, "Bid carries only unpaid fractions")
	splitTo(cross(cur), t, id, 20, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(3)
	CreateBidPool(cross(cur), id, 3, true, 4000, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "zero price", "collateral is zero", func() {
		SellToBid(cross(cur), id, true, 4000, math.I64(1), math.I64(0), bob(), 0)
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	_, first := SellToBid(cross(cur), id, true, 4000, math.I64(4), math.I64(1), bob(), 0)
	eqUint(t, "floor 1.6", first, 1)
	q, preview := QuoteBidLevel(id, true, 4000, math.I64(1))
	eqUint(t, "one more share reaches a whole coin", q, 1)
	eqUint(t, "incremental payment", preview, 1)
	paid, sold, _ := SweepBids(cross(cur), id, true, math.I64(1), 4000, math.I64(1), bob(), 0)
	eqUint(t, "sold", sold, 1)
	eqUint(t, "paid", paid, 1)
	paid, sold, _ = SweepBids(cross(cur), id, true, math.I64(10), 4000, math.I64(1), bob(), 0)
	eqUint(t, "stop at first share exhausting the bid", sold, 3)
	eqUint(t, "last coin", paid, 1)
	eqUint(t, "empty level", BidDepth(id, true, 4000), 0)
	checkInvariants(t, id)
}
