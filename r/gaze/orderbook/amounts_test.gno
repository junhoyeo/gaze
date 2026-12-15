package orderbook

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// A wallet calls each entry point of the book with a MsgCall, which passes
// only primitive arguments, so the entries that take a provider's position or
// a seller's shares take int64 amounts and convert them at the boundary
// (math.Amount). A negative amount aborts before anything moves, zero keeps
// its meaning, and the largest int64 is a valid amount that meets the same
// limits as any other.

// TestAskProviderEntriesTakeInt64Amounts covers DepositShares,
// WithdrawFromPool and MigrateAskPosition.
func TestAskProviderEntriesTakeInt64Amounts(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Ask provider amounts")
	noId := sideId(marketId, false)
	testing.SetRealm(testing.NewUserRealm(alice()))
	splitTo(cross(cur), t, marketId, 100, alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "negative deposit", "VALIDATION sharesIn is negative", func() {
		DepositShares(cross(cur), marketId, false, -1, 5000, alice())
	})
	mustAbortWith(t, "largest deposit", "transfer exceeds balance", func() {
		DepositShares(cross(cur), marketId, false, 1<<63-1, 5000, alice())
	})
	eqUint(t, "alice NO after the refused deposits", shares.BalanceOf(alice(), noId), 100)
	eqUint(t, "depth after the refused deposits", AskDepth(marketId, false, 5000), 0)

	// An empty receiver is the caller.
	DepositShares(cross(cur), marketId, false, 60, 5000, address(""))
	mustAbortWith(t, "negative withdrawal", "VALIDATION sharesToWithdraw is negative", func() {
		WithdrawFromPool(cross(cur), marketId, false, 5000, -1, alice())
	})
	mustAbortWith(t, "negative migration", "VALIDATION sharesToMigrate is negative", func() {
		MigrateAskPosition(cross(cur), marketId, false, 5000, 6000, -1, alice())
	})
	mustAbortWith(t, "largest withdrawal", "exceeds the withdrawable shares", func() {
		WithdrawFromPool(cross(cur), marketId, false, 5000, 1<<63-1, alice())
	})
	mustAbortWith(t, "largest migration", "exceeds the withdrawable shares", func() {
		MigrateAskPosition(cross(cur), marketId, false, 5000, 6000, 1<<63-1, alice())
	})
	_, withdrawable, _, _ := AskPositionOf(marketId, false, 5000, alice())
	eqUint(t, "withdrawable after the refused calls", withdrawable, 60)
	eqUint(t, "alice NO after the refused calls", shares.BalanceOf(alice(), noId), 40)
	eqUint(t, "depth of the target level", AskDepth(marketId, false, 6000), 0)
	checkInvariants(t, marketId)

	withdrawn, _ := WithdrawFromPool(cross(cur), marketId, false, 5000, 10, address(""))
	eqUint(t, "partial withdrawal", withdrawn, 10)
	migrated, _ := MigrateAskPosition(cross(cur), marketId, false, 5000, 6000, 20, address(""))
	eqUint(t, "partial migration", migrated, 20)
	// Zero withdraws or migrates every whole share.
	withdrawn, _ = WithdrawFromPool(cross(cur), marketId, false, 5000, 0, alice())
	eqUint(t, "full withdrawal", withdrawn, 30)
	migrated, _ = MigrateAskPosition(cross(cur), marketId, false, 6000, 4000, 0, alice())
	eqUint(t, "full migration", migrated, 20)
	eqUint(t, "alice NO at the end", shares.BalanceOf(alice(), noId), 80)
	eqUint(t, "depth at 4000", AskDepth(marketId, false, 4000), 20)
	checkInvariants(t, marketId)
}

// TestBidProviderEntriesTakeInt64Amounts covers WithdrawFromBidPool and
// MigrateBidPosition.
func TestBidProviderEntriesTakeInt64Amounts(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Bid provider amounts")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(100)
	CreateBidPool(cross(cur), marketId, 100, true, 5000, alice())
	mustAbortWith(t, "negative withdrawal", "VALIDATION collateralToWithdraw is negative", func() {
		WithdrawFromBidPool(cross(cur), marketId, true, 5000, -1, alice())
	})
	mustAbortWith(t, "negative migration", "VALIDATION collateralToMigrate is negative", func() {
		MigrateBidPosition(cross(cur), marketId, true, 5000, 4000, -1, alice())
	})
	mustAbortWith(t, "largest withdrawal", "exceeds the withdrawable collateral", func() {
		WithdrawFromBidPool(cross(cur), marketId, true, 5000, 1<<63-1, alice())
	})
	mustAbortWith(t, "largest migration", "exceeds the withdrawable collateral", func() {
		MigrateBidPosition(cross(cur), marketId, true, 5000, 4000, 1<<63-1, alice())
	})
	eqUint(t, "depth after the refused calls", BidDepth(marketId, true, 5000), 100)
	eqUint(t, "depth of the target level", BidDepth(marketId, true, 4000), 0)
	if coinOf(alice()) != 0 {
		t.Fatalf("the refused calls paid alice %d", coinOf(alice()))
	}
	requireBookHoldsOwed(t, marketId)

	withdrawn, _ := WithdrawFromBidPool(cross(cur), marketId, true, 5000, 30, address(""))
	eqUint(t, "partial withdrawal", withdrawn, 30)
	// Zero migrates every whole unit.
	migrated, _ := MigrateBidPosition(cross(cur), marketId, true, 5000, 4000, 0, address(""))
	eqUint(t, "full migration", migrated, 70)
	if coinOf(alice()) != 30 {
		t.Fatalf("alice received %d, want 30", coinOf(alice()))
	}
	eqUint(t, "depth at 5000", BidDepth(marketId, true, 5000), 0)
	eqUint(t, "depth at 4000", BidDepth(marketId, true, 4000), 70)
	requireBookHoldsOwed(t, marketId)
	checkInvariants(t, marketId)
}

// TestSalesTakeInt64Amounts covers a direct sale (SellToBid) and a sweep
// (SweepBids) at a price that rounds. A minimum equal to the quoted collateral
// is met, one above it aborts before anything moves, and the largest int64
// offered to a sweep sells only the shares the level takes.
func TestSalesTakeInt64Amounts(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Sale amounts")
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(10)
	CreateBidPool(cross(cur), marketId, 10, true, 3333, alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	splitTo(cross(cur), t, marketId, 40, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "negative sale", "VALIDATION sharesWanted is negative", func() {
		SellToBid(cross(cur), marketId, true, 3333, -1, 0, bob(), 0)
	})
	mustAbortWith(t, "negative sale minimum", "VALIDATION minCollateral is negative", func() {
		SellToBid(cross(cur), marketId, true, 3333, 7, -1, bob(), 0)
	})
	mustAbortWith(t, "negative sweep", "VALIDATION sharesIn is negative", func() {
		SweepBids(cross(cur), marketId, true, -1, 3333, 0, bob(), 0)
	})
	mustAbortWith(t, "negative sweep minimum", "VALIDATION minCollateralOut is negative", func() {
		SweepBids(cross(cur), marketId, true, 7, 3333, -1, bob(), 0)
	})
	// A direct sale must fit the level whole.
	mustAbortWith(t, "largest sale", "bid level has insufficient collateral", func() {
		SellToBid(cross(cur), marketId, true, 3333, 1<<63-1, 0, bob(), 0)
	})
	_, quote := QuoteBidLevel(marketId, true, 3333, math.I64(7))
	eqUint(t, "quote for seven shares", quote, 2)
	mustAbortWith(t, "sale below its minimum", "collateral below the slippage limit", func() {
		SellToBid(cross(cur), marketId, true, 3333, 7, math.ToInt64(quote)+1, bob(), 0)
	})
	mustAbortWith(t, "largest sale minimum", "collateral below the slippage limit", func() {
		SellToBid(cross(cur), marketId, true, 3333, 7, 1<<63-1, bob(), 0)
	})
	eqUint(t, "bob YES after the refused sales", shares.BalanceOf(bob(), marketId), 40)
	if coinOf(bob()) != 0 {
		t.Fatalf("the refused sales paid bob %d", coinOf(bob()))
	}
	eqUint(t, "depth after the refused sales", BidDepth(marketId, true, 3333), 10)
	requireBookHoldsOwed(t, marketId)
	checkInvariants(t, marketId)

	// An empty recipient is the seller.
	sold, received := SellToBid(cross(cur), marketId, true, 3333, 7, math.ToInt64(quote),
		address(""), 0)
	eqUint(t, "shares sold", sold, 7)
	eqUint(t, "collateral received", received, 2)

	// The rest of the level spends its last 8 coins on 24 shares.
	taken, rest := QuoteBidLevel(marketId, true, 3333, math.I64(1<<63-1))
	eqUint(t, "shares the level takes", taken, 24)
	eqUint(t, "collateral for them", rest, 8)
	got, used, levels := SweepBids(cross(cur), marketId, true, 1<<63-1, 3333, math.ToInt64(rest),
		address(""), 0)
	eqUint(t, "swept shares", used, 24)
	eqUint(t, "swept collateral", got, 8)
	if levels != 1 {
		t.Fatalf("levels filled: %d", levels)
	}
	eqUint(t, "bob YES at the end", shares.BalanceOf(bob(), marketId), 9)
	if coinOf(bob()) != 10 {
		t.Fatalf("bob received %d, want 10", coinOf(bob()))
	}
	eqUint(t, "depth at the end", BidDepth(marketId, true, 3333), 0)
	requireBookHoldsOwed(t, marketId)
	checkInvariants(t, marketId)
}
