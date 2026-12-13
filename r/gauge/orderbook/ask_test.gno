package orderbook

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// TestMintAndPoolPlacesAsk covers the mintAndPool path: the caller keeps one
// side and the other side becomes inventory at the chosen price level.
func TestMintAndPoolPlacesAsk(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook mint and pool")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	poolId := MintAndPool(cross(cur), marketId, 10, true, 4000, alice())
	if poolId == "" {
		t.Fatal("empty pool id")
	}
	// The book credits the market realm and spends the credit on the split.
	if free := pamm.FreeReserve(Denom); free != 0 {
		t.Fatalf("the market realm holds %d of free reserve", free)
	}

	// Alice keeps the YES side and the pool offers the NO side.
	eqUint(t, "alice yes", shares.BalanceOf(alice(), marketId), 10)
	eqUint(t, "pool shares", AskDepth(marketId, false, 4000), 10)
	totalShares, totalScaled, earned := AskInfo(marketId, false, 4000)
	eqUint(t, "pool total shares", totalShares, 10)
	eqUint(t, "pool scaled", totalScaled, 10)
	eqUint(t, "pool earned", earned, 0)
	eqUint(t, "owed", OwedOf(marketId), 0)

	// The level is discoverable.
	price, depth := BestAsk(marketId, false)
	if price != 4000 {
		t.Fatalf("best ask price: %d", price)
	}
	eqUint(t, "best ask depth", depth, 10)
	checkInvariants(t, marketId)
}

// TestFillAskBasic covers a full fill at one level and the claim of the proceeds.
func TestFillAskBasic(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook fill basic")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 4000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(4)
	bought, paid := FillAsk(cross(cur), marketId, false, 4000, 10, 0, bob(), 0)
	eqUint(t, "shares bought", bought, 10)
	eqUint(t, "collateral paid", paid, 4)
	eqUint(t, "bob no shares", shares.BalanceOf(bob(), sideId(marketId, false)), 10)
	eqUint(t, "pool shares", AskDepth(marketId, false, 4000), 0)
	eqUint(t, "owed", OwedOf(marketId), 4)

	// The filled level leaves the book.
	price, _ := BestAsk(marketId, false)
	if price != 0 {
		t.Fatalf("a filled level must leave the book, got %d", price)
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	claimed := ClaimProceeds(cross(cur), marketId, false, 4000, alice())
	eqUint(t, "alice claim", claimed, 4)
	eqUint(t, "owed after claim", OwedOf(marketId), 0)
	if bookBalance() != 0 {
		t.Fatalf("realm retained %d", bookBalance())
	}

	// A second claim pays nothing.
	if !ClaimProceeds(cross(cur), marketId, false, 4000, alice()).IsZero() {
		t.Fatal("second claim paid again")
	}
	checkInvariants(t, marketId)
}

// TestDepositSharesPlacesExisting covers the depositSharesToPool path, where the
// provider already owns the shares it puts on sale.
func TestDepositSharesPlacesExisting(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook deposit shares")

	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 50, bob())
	eqUint(t, "bob no shares", shares.BalanceOf(bob(), sideId(marketId, false)), 50)

	poolId := DepositShares(cross(cur), marketId, false, math.I64(50), 6000, bob())
	if poolId == "" {
		t.Fatal("empty pool id")
	}
	eqUint(t, "bob no shares after deposit", shares.BalanceOf(bob(), sideId(marketId, false)), 0)
	eqUint(t, "pool shares", AskDepth(marketId, false, 6000), 50)

	// A buyer pays the level price.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(30)
	_, paid := FillAsk(cross(cur), marketId, false, 6000, 50, 0, carol(), 0)
	eqUint(t, "collateral paid", paid, 30)

	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "bob claim", ClaimProceeds(cross(cur), marketId, false, 6000, bob()), 30)
	checkInvariants(t, marketId)
}

// TestPartialFillThenWithdraw covers the cancel path: the unfilled shares return
// to the provider and the pending proceeds are paid in the same call.
func TestPartialFillThenWithdraw(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook partial fill withdraw")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 5000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(3)
	FillAsk(cross(cur), marketId, false, 5000, 6, 0, bob(), 0)

	// The provider cancels the remaining position. The claim comes with it.
	testing.SetRealm(testing.NewUserRealm(alice()))
	withdrawn, claimed := WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), alice())
	eqUint(t, "withdrawn shares", withdrawn, 4)
	eqUint(t, "claimed proceeds", claimed, 3)
	eqUint(t, "alice no shares", shares.BalanceOf(alice(), sideId(marketId, false)), 4)
	eqUint(t, "pool shares", AskDepth(marketId, false, 5000), 0)

	// The level is gone once the inventory is.
	price, _ := BestAsk(marketId, false)
	if price != 0 {
		t.Fatalf("empty level still listed: %d", price)
	}
	checkInvariants(t, marketId)
}

// TestMultipleProvidersProportional covers proportional proceeds: two providers
// of 6 and 4 units split a fill of 5 collateral into 3 and 2.
func TestMultipleProvidersProportional(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook proportional proceeds")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(6)
	MintAndPool(cross(cur), marketId, 6, true, 5000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(4)
	MintAndPool(cross(cur), marketId, 4, true, 5000, bob())

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(5)
	bought, _ := FillAsk(cross(cur), marketId, false, 5000, 10, 0, carol(), 0)
	eqUint(t, "shares bought", bought, 10)

	testing.SetRealm(testing.NewUserRealm(alice()))
	eqUint(t, "alice claim", ClaimProceeds(cross(cur), marketId, false, 5000, alice()), 3)
	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "bob claim", ClaimProceeds(cross(cur), marketId, false, 5000, bob()), 2)
	checkInvariants(t, marketId)
}

// TestPriceTiersStaySeparate covers independent price levels: each fill reaches
// only the pool of its own level.
func TestPriceTiersStaySeparate(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook price tiers")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(5)
	MintAndPool(cross(cur), marketId, 5, true, 4000, alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(5)
	MintAndPool(cross(cur), marketId, 5, true, 6000, bob())

	// The cheaper level is the best ask and comes first in the book.
	book := GetOrderbook(marketId, false)
	if len(book.Asks) != 2 {
		t.Fatalf("active ask levels: %d", len(book.Asks))
	}
	if book.Asks[0].PriceBps != 4000 || book.Asks[1].PriceBps != 6000 {
		t.Fatalf("ask order: %d then %d", book.Asks[0].PriceBps, book.Asks[1].PriceBps)
	}

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(2)
	bought, paid := FillAsk(cross(cur), marketId, false, 4000, 5, 0, carol(), 0)
	eqUint(t, "cheap fill shares", bought, 5)
	eqUint(t, "cheap fill collateral", paid, 2)

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(3)
	bought, paid = FillAsk(cross(cur), marketId, false, 6000, 5, 0, carol(), 0)
	eqUint(t, "dear fill shares", bought, 5)
	eqUint(t, "dear fill collateral", paid, 3)

	testing.SetRealm(testing.NewUserRealm(alice()))
	eqUint(t, "alice claim", ClaimProceeds(cross(cur), marketId, false, 4000, alice()), 2)
	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "bob claim", ClaimProceeds(cross(cur), marketId, false, 6000, bob()), 3)
	checkInvariants(t, marketId)
}

// TestLateJoinerDoesNotTakeEarlierProceeds covers the accumulator: a provider
// that joins after a fill earns from later fills only.
func TestLateJoinerDoesNotTakeEarlierProceeds(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook late joiner ask")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(50)
	MintAndPool(cross(cur), marketId, 50, true, 5000, alice())

	// First fill: 20 shares for 10 collateral, all of it earned by alice.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(10)
	FillAsk(cross(cur), marketId, false, 5000, 20, 0, carol(), 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "bob claim before joining", ClaimProceeds(cross(cur), marketId, false, 5000, bob()), 0)

	// Bob joins after the first fill with half the remaining inventory.
	fundBook(20)
	DepositSharesFromProvider(cur, t, marketId, bob(), 20, 5000)

	// Second fill: 10 shares for 5 collateral. Bob owns 20 of the 50 remaining
	// units, so he earns 2 of the 5 and alice earns 3.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(5)
	FillAsk(cross(cur), marketId, false, 5000, 10, 0, carol(), 0)

	testing.SetRealm(testing.NewUserRealm(alice()))
	eqUint(t, "alice claim", ClaimProceeds(cross(cur), marketId, false, 5000, alice()), 13)
	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "bob claim", ClaimProceeds(cross(cur), marketId, false, 5000, bob()), 2)
	checkInvariants(t, marketId)
}

// DepositSharesFromProvider mints shares to a holder and places them on sale,
// which is how a new provider joins a market through the book.
func DepositSharesFromProvider(cur realm, t *testing.T, marketId string, who address,
	amount int64, priceBps int64) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	splitTo(cross(cur), t, marketId, amount, who)
	testing.SetRealm(testing.NewUserRealm(who))
	DepositShares(cross(cur), marketId, false, math.I64(amount), priceBps, who)
}

// TestWithdrawBeforeAnyFill covers a cancel with no fills at all.
func TestWithdrawBeforeAnyFill(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook withdraw before fill")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 5000, alice())

	withdrawn, claimed := WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), alice())
	eqUint(t, "withdrawn", withdrawn, 10)
	eqUint(t, "claimed", claimed, 0)
	eqUint(t, "alice no shares", shares.BalanceOf(alice(), sideId(marketId, false)), 10)
	checkInvariants(t, marketId)
}

// TestExitDepletedAskPool covers a level that a fill emptied: it takes a new
// deposit at once, and the exit of the old provider still pays exactly what its
// cycle earned and leaves the new cycle alone.
//
// A panic that crosses a realm boundary is observed with revive, which does not
// roll back the mutations made before it, so the abort case runs on a market of
// its own and the verified lifecycle runs on a clean one.
func TestExitDepletedAskPool(cur realm, t *testing.T) {
	resetRealm()

	// Market A holds the abort case.
	marketA := newMarket(cur, t, "Orderbook depleted ask abort")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(100)
	MintAndPool(cross(cur), marketA, 100, true, 5000, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(50)
	FillAsk(cross(cur), marketA, false, 5000, 100, 0, bob(), 0)

	// Withdrawing from a depleted pool has no share to return.
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "withdraw from a depleted pool", "no shares to withdraw", func() {
		WithdrawFromPool(cross(cur), marketA, false, 5000, uint256.Zero(), alice())
	})

	// Market B verifies the refill and the exit.
	marketB := newMarket(cur, t, "Orderbook depleted ask exit")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(100)
	MintAndPool(cross(cur), marketB, 100, true, 5000, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(50)
	FillAsk(cross(cur), marketB, false, 5000, 100, 0, bob(), 0)

	// A new provider joins before the old one exits.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(10)
	MintAndPool(cross(cur), marketB, 10, true, 5000, carol())
	eqUint(t, "new provider shares", AskDepth(marketB, false, 5000), 10)

	testing.SetRealm(testing.NewUserRealm(alice()))
	eqUint(t, "exit claim", ExitDepletedAskPool(cross(cur), marketB, false, 5000, alice()), 50)
	scaled, withdrawable, pending, paid := AskPositionOf(marketB, false, 5000, alice())
	eqUint(t, "old provider units", scaled, 0)
	eqUint(t, "old provider withdrawable", withdrawable, 0)
	eqUint(t, "old provider pending", pending, 0)
	eqUint(t, "old provider paid", paid, 50)
	_, units, _ := AskInfo(marketB, false, 5000)
	eqUint(t, "units of the new cycle", units, 10)
	_, withdrawable, _, _ = AskPositionOf(marketB, false, 5000, carol())
	eqUint(t, "new provider withdrawable", withdrawable, 10)
	checkInvariants(t, marketB)
}

// TestMigrateAskPosition moves a position between levels without leaving the
// realm, and pays the proceeds the old level earned.
func TestMigrateAskPosition(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook migrate ask")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 3000, alice())

	// A part of the level fills, and the migration carries its proceeds along.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(2)
	FillAsk(cross(cur), marketId, false, 3000, 4, 0, bob(), 0)

	testing.SetRealm(testing.NewUserRealm(alice()))
	migrated, claimed := MigrateAskPosition(cross(cur), marketId, false, 3000, 4500,
		uint256.Zero(), alice())
	eqUint(t, "migrated shares", migrated, 6)
	eqUint(t, "claimed proceeds", claimed, 2)
	eqUint(t, "old level", AskDepth(marketId, false, 3000), 0)
	eqUint(t, "new level", AskDepth(marketId, false, 4500), 6)
	price, _ := BestAsk(marketId, false)
	if price != 4500 {
		t.Fatalf("best ask after migration: %d", price)
	}
	checkInvariants(t, marketId)
}

// TestMigrateAskPositionPartial moves only the requested part of a position and
// leaves the rest on the old level.
func TestMigrateAskPositionPartial(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Orderbook migrate ask partial")

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 3000, alice())

	migrated, claimed := MigrateAskPosition(cross(cur), marketId, false, 3000, 7000,
		math.I64(4), alice())
	eqUint(t, "migrated shares", migrated, 4)
	eqUint(t, "claimed proceeds", claimed, 0)
	eqUint(t, "old level depth", AskDepth(marketId, false, 3000), 6)
	eqUint(t, "new level depth", AskDepth(marketId, false, 7000), 4)

	book := GetOrderbook(marketId, false)
	if len(book.Asks) != 2 || book.Asks[0].PriceBps != 3000 || book.Asks[1].PriceBps != 7000 {
		t.Fatalf("book after migration: %d levels", len(book.Asks))
	}
	checkInvariants(t, marketId)
}

// TestAskRoundTripsThroughMarketLifecycle keeps the orderbook consistent with a
// market that closes: placement stops, while claims and withdrawals continue.
func TestAskRoundTripsThroughMarketLifecycle(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := pamm.CreateMarket(cross(cur), "Orderbook lifecycle", alice(), Denom,
		nowUnix()+7200, true)

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	MintAndPool(cross(cur), marketId, 10, true, 5000, alice())

	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), marketId)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(5)
	mustAbort(t, "fill after close", func() {
		FillAsk(cross(cur), marketId, false, 5000, 10, 0, bob(), 0)
	})
	mustAbort(t, "deposit after close", func() {
		DepositShares(cross(cur), marketId, true, math.I64(1), 5000, bob())
	})

	// A provider can still cancel its order and take its shares back.
	testing.SetRealm(testing.NewUserRealm(alice()))
	withdrawn, _ := WithdrawFromPool(cross(cur), marketId, false, 5000, uint256.Zero(), alice())
	eqUint(t, "withdrawn after close", withdrawn, 10)
	checkInvariants(t, marketId)
	_ = uint256.Zero()
}
