package orderbook

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
)

// requireBookHoldsOwed proves that the book keeps exactly what its pools owe,
// so no payment was left in the realm uncredited.
func requireBookHoldsOwed(t *testing.T, marketId string) {
	t.Helper()
	if !uint256.NewUint(uint64(bookBalance())).Eq(OwedOf(marketId)) {
		t.Fatalf("book holds %d but owes %s", bookBalance(), OwedOf(marketId).String())
	}
}

// TestFillAskRequiresTheExactPrice is the owner's reproduction: a fill that
// costs 40 aborts when the call sends 50, and also when it sends 39.
func TestFillAskRequiresTheExactPrice(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook exact fill")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(200)
	MintAndPool(cross(cur), marketId, 200, true, 4000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(40)
	_, paid := FillAsk(cross(cur), marketId, false, 4000, 100, 0, bob(), 0)
	eqUint(t, "collateral paid", paid, 40)
	requireBookHoldsOwed(t, marketId)

	for _, sent := range []int64{50, 39} {
		fundBook(sent)
		mustAbortWith(t, "fill paid "+math.FormatI64(sent), "exactly", func() {
			FillAsk(cross(cur), marketId, false, 4000, 100, 0, bob(), 0)
		})
	}
	eqUint(t, "depth after the refused fills", AskDepth(marketId, false, 4000), 100)
}

// TestMintAndPoolRequiresTheExactCollateral refuses an overpayment and an
// underpayment of the collateral that the mint consumes.
func TestMintAndPoolRequiresTheExactCollateral(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook exact mint")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(40)
	MintAndPool(cross(cur), marketId, 40, true, 5000, alice())
	requireBookHoldsOwed(t, marketId)

	for _, sent := range []int64{50, 39} {
		fundBook(sent)
		mustAbortWith(t, "mint paid "+math.FormatI64(sent), "exactly", func() {
			MintAndPool(cross(cur), marketId, 40, true, 5000, alice())
		})
	}
	eqUint(t, "depth after the refused mints", AskDepth(marketId, false, 5000), 40)
}

// TestCreateBidPoolRequiresTheExactCollateral refuses an overpayment and an
// underpayment of the collateral that the bid escrows.
func TestCreateBidPoolRequiresTheExactCollateral(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook exact bid")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(40)
	CreateBidPool(cross(cur), marketId, 40, true, 5000, alice())
	requireBookHoldsOwed(t, marketId)

	for _, sent := range []int64{50, 39} {
		fundBook(sent)
		mustAbortWith(t, "bid paid "+math.FormatI64(sent), "exactly", func() {
			CreateBidPool(cross(cur), marketId, 40, true, 5000, alice())
		})
	}
	eqUint(t, "depth after the refused bids", BidDepth(marketId, true, 5000), 40)
}

// TestSweepAsksTakesTheCeilingAndRefundsTheRest sends exactly the ceiling of a
// sweep. The book keeps what the levels consume and refunds the rest to the
// payer, and a call that sends more or less than the ceiling aborts.
func TestSweepAsksTakesTheCeilingAndRefundsTheRest(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook sweep takes the ceiling")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(20)
	MintAndPool(cross(cur), marketId, 20, true, 5000, alice())

	// Ten shares at fifty percent cost 5 of the ceiling of 8.
	testing.SetRealm(testing.NewUserRealm(bob()))
	before := coinOf(bob())
	fundBook(8)
	sharesOut, used, _ := SweepAsks(cross(cur), marketId, false, 8, 5000,
		10, bob(), address(""), 0)
	eqUint(t, "shares bought", sharesOut, 16)
	eqUint(t, "collateral used", used, 8)

	fundBook(8)
	sharesOut, used, _ = SweepAsks(cross(cur), marketId, false, 8, 5000,
		0, bob(), address(""), 0)
	eqUint(t, "shares bought from the rest", sharesOut, 4)
	eqUint(t, "collateral used from the rest", used, 2)
	if got := coinOf(bob()) - before; got != 6 {
		t.Fatalf("payer refund: got %d, want 6", got)
	}
	requireBookHoldsOwed(t, marketId)

	for _, sent := range []int64{9, 7} {
		fundBook(sent)
		mustAbortWith(t, "sweep paid "+math.FormatI64(sent), "exactly", func() {
			SweepAsks(cross(cur), marketId, false, 8, 5000, 0, bob(),
				address(""), 0)
		})
	}
}

// TestRefusesACoinOtherThanTheCollateral refuses a call that sends another
// coin next to the exact collateral, so that coin is not stranded here.
func TestRefusesACoinOtherThanTheCollateral(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook other coin")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(40)
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 40), chain.NewCoin("uother", 1)))
	mustAbortWith(t, "bid with another coin", "other than the collateral", func() {
		CreateBidPool(cross(cur), marketId, 40, true, 5000, alice())
	})
}

// TestPaidEntryPointsRejectNegativeAmounts checks the int64 boundary that lets
// a MsgCall pass amounts: a negative amount aborts before any payment check.
func TestPaidEntryPointsRejectNegativeAmounts(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook negative amounts")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(0)
	mustAbortWith(t, "negative mint", "VALIDATION collateralIn is negative", func() {
		MintAndPool(cross(cur), marketId, -40, true, 5000, alice())
	})
	mustAbortWith(t, "negative bid", "VALIDATION collateralIn is negative", func() {
		CreateBidPool(cross(cur), marketId, -40, true, 5000, alice())
	})
	mustAbortWith(t, "negative fill", "VALIDATION sharesWanted is negative", func() {
		FillAsk(cross(cur), marketId, false, 4000, -100, 0, alice(), 0)
	})
	mustAbortWith(t, "negative fill ceiling", "VALIDATION maxCollateral is negative", func() {
		FillAsk(cross(cur), marketId, false, 4000, 100, -1, alice(), 0)
	})
	mustAbortWith(t, "negative sweep", "VALIDATION collateralIn is negative", func() {
		SweepAsks(cross(cur), marketId, true, -20, 6000, 0, alice(), alice(), 0)
	})
	mustAbortWith(t, "negative sweep minimum", "VALIDATION minSharesOut is negative", func() {
		SweepAsks(cross(cur), marketId, true, 20, 6000, -1, alice(), alice(), 0)
	})
}
