package orderbook

import (
	"chain"
	"chain/runtime"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// TestDeadlineEnforced covers the deadline guard of the order entry points. The
// guard runs before any state change, so one market can carry every case.
func TestDeadlineEnforced(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook deadline")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 5000, alice())

	expired := nowUnix() - 1
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(1)
	mustAbort(t, "expired ask fill", func() {
		FillAsk(cross(cur), marketId, false, 5000, 2, 0, bob(), expired)
	})
	mustAbort(t, "expired ask sweep", func() {
		SweepAsks(cross(cur), marketId, false, 5, 5000, 0, bob(),
			bob(), expired)
	})

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	CreateBidPool(cross(cur), marketId, 10, true, 4000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 10, bob())
	mustAbort(t, "expired bid fill", func() {
		SellToBid(cross(cur), marketId, true, 4000, 2, 0, bob(), expired)
	})
	mustAbort(t, "expired bid sweep", func() {
		SweepBids(cross(cur), marketId, true, 2, 4000, 0, bob(), expired)
	})

	// A zero deadline means no deadline, and a future one is accepted.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(1)
	FillAsk(cross(cur), marketId, false, 5000, 2, 0, bob(), nowUnix()+60)
	checkInvariants(t, marketId)
}

// TestPriceBounds covers the price guard of the entry points.
func TestPriceBounds(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook price bounds")

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 10, bob())
	mustAbort(t, "zero price deposit", func() {
		DepositShares(cross(cur), marketId, false, 1, 0, bob())
	})
	mustAbort(t, "full price deposit", func() {
		DepositShares(cross(cur), marketId, false, 1, 10000, bob())
	})

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	mustAbort(t, "zero price bid", func() {
		CreateBidPool(cross(cur), marketId, 10, true, 0, alice())
	})
	mustAbort(t, "full price bid", func() {
		CreateBidPool(cross(cur), marketId, 10, true, 10000, alice())
	})
	checkInvariants(t, marketId)
}

// TestZeroAmounts covers the amount guards of the entry points.
func TestZeroAmounts(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook zero amounts")

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 10, bob())
	mustAbort(t, "zero share deposit", func() {
		DepositShares(cross(cur), marketId, false, 0, 5000, bob())
	})
	mustAbort(t, "zero ask fill", func() {
		FillAsk(cross(cur), marketId, false, 5000, 0, 0, bob(), 0)
	})
	mustAbort(t, "zero bid fill", func() {
		SellToBid(cross(cur), marketId, true, 5000, 0, 0, bob(), 0)
	})
	mustAbort(t, "zero bid sweep", func() {
		SweepBids(cross(cur), marketId, true, 0, 5000, 0, bob(), 0)
	})

	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "zero collateral bid", func() {
		CreateBidPool(cross(cur), marketId, 0, true, 5000, alice())
	})
	mustAbort(t, "zero collateral mint and pool", func() {
		MintAndPool(cross(cur), marketId, 0, true, 5000, alice())
	})
	mustAbort(t, "zero collateral sweep", func() {
		SweepAsks(cross(cur), marketId, false, 0, 5000, 0,
			alice(), alice(), 0)
	})
	checkInvariants(t, marketId)
}

// TestCollateralMustBeSent proves that an order that promises collateral without
// delivering it is rejected. No funds are issued in this test, which is why the
// realm balance stays empty.
func TestCollateralMustBeSent(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook missing collateral")

	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "bid without collateral", func() {
		CreateBidPool(cross(cur), marketId, 10, true, 5000, alice())
	})
	mustAbort(t, "mint and pool without collateral", func() {
		MintAndPool(cross(cur), marketId, 10, true, 5000, alice())
	})

	// A level exists because a provider placed it, but a buyer that sends
	// nothing cannot fill it.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 5000, alice())
	bookSpend := bookBalance()
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	mustAbort(t, "fill without collateral", func() {
		FillAsk(cross(cur), marketId, false, 5000, 10, 0, bob(), 0)
	})
	mustAbort(t, "sweep without collateral", func() {
		SweepAsks(cross(cur), marketId, false, 1, 5000, 0, bob(),
			bob(), 0)
	})
	if bookBalance() != bookSpend {
		t.Fatalf("a rejected order moved collateral: %d to %d", bookSpend, bookBalance())
	}
	checkInvariants(t, marketId)
}

// TestCollateralMustComeFromTheCaller proves that collateral already held for
// another market cannot fund a new order. Without this guard a caller could mint
// against the inventory of somebody else.
func TestCollateralMustComeFromTheCaller(cur realm, t *testing.T) {
	resetRealm()
	marketA := newMarket(cur, t, "Orderbook free float source")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(100)
	CreateBidPool(cross(cur), marketA, 100, true, 5000, alice())

	// The book holds a hundred units, but a new order on another market must
	// still deliver its own collateral.
	marketB := newMarket(cur, t, "Orderbook free float target")
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	mustAbort(t, "mint against the free float", func() {
		MintAndPool(cross(cur), marketB, 10, true, 5000, bob())
	})
	mustAbort(t, "bid against the free float", func() {
		CreateBidPool(cross(cur), marketB, 10, true, 5000, bob())
	})
	if bookBalance() != 100 {
		t.Fatalf("the free float moved: %d", bookBalance())
	}
	checkInvariants(t, marketA)
}

// TestCollateralFromAScriptIsRefused proves that a MsgRun script cannot pay the
// book. OriginSend reports the script's coins, but they stay with its caller,
// so a bid funded that way would draw on the collateral of other users.
func TestCollateralFromAScriptIsRefused(cur realm, t *testing.T) {
	resetRealm()
	marketA := newMarket(cur, t, "Orderbook script source")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(100)
	CreateBidPool(cross(cur), marketA, 100, true, 5000, alice())

	marketB := newMarket(cur, t, "Orderbook script target")
	testing.SetRealm(runtime.NewRealm(dave(), "gno.land/e/"+dave().String()+"/run"))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 100)))
	mustAbortWith(t, "bid from a script", "direct user call", func() {
		CreateBidPool(cross(cur), marketB, 100, true, 5000, dave())
	})
	testing.SetOriginSend(chain.NewCoins())
	if bookBalance() != 100 {
		t.Fatalf("the book's collateral moved: %d", bookBalance())
	}
	checkInvariants(t, marketA)
}

// TestCollateralCreditIsRestricted proves that only deployment realms may credit
// the market realm reserve. The orderbook path is one of them, which the mint
// path of the previous test already exercised.
func TestCollateralCreditIsRestricted(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "user credit of the market reserve", func() {
		pamm.Credit(cross(cur), math.I64(1_000_000))
	})
}

// TestMissingLiquidity covers the depth guards of the order entry points.
func TestMissingLiquidity(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook missing liquidity")

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(10)
	mustAbort(t, "fill a level that has no pool", func() {
		FillAsk(cross(cur), marketId, false, 5000, 1, 0, bob(), 0)
	})
	mustAbort(t, "sell to a level that has no pool", func() {
		SellToBid(cross(cur), marketId, true, 5000, 1, 0, bob(), 0)
	})
	mustAbort(t, "withdraw from a level that has no pool", func() {
		WithdrawFromPool(cross(cur), marketId, false, 5000, 0, bob())
	})
	mustAbort(t, "exit a level that has no pool", func() {
		ExitDepletedAskPool(cross(cur), marketId, false, 5000, bob())
	})
}

// TestFillSlippageLimit covers the collateral ceiling of an ask fill.
func TestFillSlippageLimit(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook fill slippage")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 4000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(4)
	mustAbort(t, "fill above the collateral ceiling", func() {
		FillAsk(cross(cur), marketId, false, 4000, 10, 3, bob(), 0)
	})
	// The same fill passes with the ceiling at the exact cost.
	bought, paid := FillAsk(cross(cur), marketId, false, 4000, 10, 4,
		bob(), 0)
	eqUint(t, "shares bought", bought, 10)
	eqUint(t, "collateral paid", paid, 4)
	checkInvariants(t, marketId)
}

// TestInterleavedBookKeepsInvariants runs a long sequence that mixes both sides
// of the book and checks the accounting after every step.
func TestInterleavedBookKeepsInvariants(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook interleaved")

	// Two ask levels on the NO side.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(100)
	MintAndPool(cross(cur), marketId, 100, true, 4000, alice())
	checkInvariants(t, marketId)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(50)
	MintAndPool(cross(cur), marketId, 50, true, 4500, bob())
	checkInvariants(t, marketId)

	// Two bid levels on the YES side.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, 100, true, 3500, carol())
	checkInvariants(t, marketId)

	testing.SetRealm(testing.NewUserRealm(dave()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, 100, true, 3000, dave())
	checkInvariants(t, marketId)

	// Bob sells YES into both bid levels.
	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 180, bob())
	checkInvariants(t, marketId)

	sold, received := SellToBid(cross(cur), marketId, true, 3500, 100, 0, bob(), 0)
	eqUint(t, "shares sold at 3500", sold, 100)
	eqUint(t, "collateral at 3500", received, 35)
	checkInvariants(t, marketId)

	_, received = SellToBid(cross(cur), marketId, true, 3000, 80, 0, bob(), 0)
	eqUint(t, "collateral at 3000", received, 24)
	checkInvariants(t, marketId)

	// A buyer fills both ask levels.
	testing.SetRealm(testing.NewUserRealm(dave()))
	fundBook(24)
	_, paid := FillAsk(cross(cur), marketId, false, 4000, 60, 0, dave(), 0)
	eqUint(t, "collateral at 4000", paid, 24)
	checkInvariants(t, marketId)

	fundBook(9)
	_, paid = FillAsk(cross(cur), marketId, false, 4500, 20, 0, dave(), 0)
	eqUint(t, "collateral at 4500", paid, 9)
	checkInvariants(t, marketId)

	// Both sides settle what they earned.
	testing.SetRealm(testing.NewUserRealm(alice()))
	eqUint(t, "alice proceeds", ClaimProceeds(cross(cur), marketId, false, 4000, alice()), 24)
	checkInvariants(t, marketId)

	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "bob proceeds", ClaimProceeds(cross(cur), marketId, false, 4500, bob()), 9)
	checkInvariants(t, marketId)

	testing.SetRealm(testing.NewUserRealm(carol()))
	eqUint(t, "carol shares", ClaimBidShares(cross(cur), marketId, true, 3500, carol()), 100)
	checkInvariants(t, marketId)

	testing.SetRealm(testing.NewUserRealm(dave()))
	eqUint(t, "dave shares", ClaimBidShares(cross(cur), marketId, true, 3000, dave()), 80)
	checkInvariants(t, marketId)

	// Alice cancels the rest of her level and Bob moves his to a new price.
	testing.SetRealm(testing.NewUserRealm(alice()))
	withdrawn, _ := WithdrawFromPool(cross(cur), marketId, false, 4000, 0, alice())
	eqUint(t, "alice withdrawn", withdrawn, 40)
	checkInvariants(t, marketId)

	testing.SetRealm(testing.NewUserRealm(bob()))
	migrated, _ := MigrateAskPosition(cross(cur), marketId, false, 4500, 5000, 20, bob())
	eqUint(t, "bob migrated", migrated, 20)
	checkInvariants(t, marketId)

	// The book still reports what is left.
	book := GetOrderbook(marketId, false)
	if len(book.Asks) != 2 || book.Asks[0].PriceBps != 4500 || book.Asks[1].PriceBps != 5000 {
		t.Fatalf("ask levels at the end: %d", len(book.Asks))
	}
	yes := GetOrderbook(marketId, true)
	if len(yes.Bids) != 2 || yes.Bids[0].PriceBps != 3500 || yes.Bids[1].PriceBps != 3000 {
		t.Fatalf("bid levels at the end: %d", len(yes.Bids))
	}
	if !OwedOf(marketId).Eq(RecomputeOwed(marketId)) {
		t.Fatalf("owed at the end: %s vs %s", OwedOf(marketId).String(),
			RecomputeOwed(marketId).String())
	}
	eqUint(t, "remaining collateral", OwedOf(marketId), 141)
}

// TestRouterPaysAsADeploymentRealm covers the book's trusted path on its own:
// the router realm moves the user's coins into the book, then calls it. The
// book accepts that without an origin check, but still needs the coins, and a
// realm that is not a deployment realm cannot pay at all.
func TestRouterPaysAsADeploymentRealm(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook router payment")
	router := testing.NewCodeRealm(shares.RouterPath)
	testing.SetOriginSend(chain.NewCoins())

	testing.SetRealm(router)
	mustAbortWith(t, "router bid without the coins", "below the order size", func() {
		CreateBidPool(cross(cur), marketId, 100, true, 3000, router.Address())
	})

	testing.IssueCoins(bookAddr(), chain.NewCoins(chain.NewCoin(Denom, 100)))
	testing.SetRealm(router)
	CreateBidPool(cross(cur), marketId, 100, true, 3000, router.Address())
	eqUint(t, "bid depth", BidDepth(marketId, true, 3000), 100)

	testing.IssueCoins(bookAddr(), chain.NewCoins(chain.NewCoin(Denom, 10)))
	testing.SetRealm(router)
	MintAndPool(cross(cur), marketId, 10, true, 4000, router.Address())
	eqUint(t, "router YES", shares.BalanceOf(router.Address(), sideId(marketId, true)), 10)

	testing.IssueCoins(bookAddr(), chain.NewCoins(chain.NewCoin(Denom, 4)))
	testing.SetRealm(router)
	bought, paid := FillAsk(cross(cur), marketId, false, 4000, 10, 0,
		router.Address(), 0)
	eqUint(t, "shares bought", bought, 10)
	eqUint(t, "collateral paid", paid, 4)
	if got := bookBalance(); got != 104 {
		t.Fatalf("book balance: %d", got)
	}
	checkInvariants(t, marketId)

	other := testing.NewCodeRealm("gno.land/r/other/payer")
	testing.IssueCoins(bookAddr(), chain.NewCoins(chain.NewCoin(Denom, 100)))
	testing.SetRealm(other)
	mustAbortWith(t, "bid from another realm", "direct user call or a deployment realm", func() {
		CreateBidPool(cross(cur), marketId, 100, true, 3000, other.Address())
	})
}

// A routed lot shares its invoice with direct fills on the same level. The
// router must settle the quoted payment exactly, even if the change favors it.
func TestRoutingLevelExactInvoices(cur realm, t *testing.T) {
	resetRealm()
	id := bookWithAsks(cur, t, "Routed invoices", []int64{4000, 5000}, []int64{5, 10})
	fundBook(3)
	CreateBidPool(cross(cur), id, 3, false, 6000, alice())
	fundBook(2)
	CreateBidPool(cross(cur), id, 2, false, 5000, alice())

	router := testing.NewCodeRealm(shares.RouterPath)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(1)
	FillAsk(cross(cur), id, false, 4000, 1, 1, router.Address(), 0)
	// One share already cost one coin, so four more only cost one.
	large := math.Add(math.I64(9223372036854775807), math.I64(1))
	q, pay := QuoteAskLevel(id, false, 4000, large)
	eqUint(t, "quoted shares", q, 4)
	eqUint(t, "quoted payment", pay, 1)
	mustAbortWith(t, "direct call", "only the router", func() {
		FillRoutingLevel(cross(cur), id, false, true, 4000, q, pay, bob())
	})
	testing.SetOriginSend(chain.NewCoins())
	testing.SetRealm(router)
	testing.IssueCoins(bookAddr(), chain.NewCoins(chain.NewCoin(Denom, 1)))
	mustAbortWith(t, "stale overpayment", "ask invoice changed", func() {
		FillRoutingLevel(cross(cur), id, false, true, 4000, q, math.I64(2), router.Address())
	})
	got, paid := FillRoutingLevel(cross(cur), id, false, true, 4000, q, pay, router.Address())
	eqUint(t, "bought", got, 4)
	eqUint(t, "paid", paid, 1)
	eqUint(t, "untouched ask", AskDepth(id, false, 5000), 10)

	// Three shares earned one coin. The remaining two earn two, not one.
	SellToBid(cross(cur), id, false, 6000, 3, 1, bob(), 0)
	q, pay = QuoteBidLevel(id, false, 6000, large)
	eqUint(t, "quoted sale", q, 2)
	eqUint(t, "quoted proceeds", pay, 2)
	mustAbortWith(t, "stale underpayment", "bid invoice changed", func() {
		FillRoutingLevel(cross(cur), id, false, false, 6000, q, math.I64(1), bob())
	})
	sold, received := FillRoutingLevel(cross(cur), id, false, false, 6000, q, pay, bob())
	eqUint(t, "sold", sold, 2)
	eqUint(t, "received", received, 2)
	eqUint(t, "untouched bid", BidDepth(id, false, 5000), 2)
	eqUint(t, "router balance", shares.BalanceOf(router.Address(), sideId(id, false)), 0)
	if coinOf(bob()) != 3 {
		t.Fatalf("seller received %d, want 3", coinOf(bob()))
	}
	requireBookHoldsOwed(t, id)
	checkInvariants(t, id)
}
