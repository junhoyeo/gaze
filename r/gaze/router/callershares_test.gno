package router

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// A wallet sends each operation as its own call to the realm that owns it, and
// each call acts for its caller alone: a deposit, a withdrawal and a sale at
// the router, an ask and a sale to a bid at the order book, and a merge at the
// market realm take the caller's shares or redeem the caller's position. The
// router holds the vault inventory of its providers, and a call of another
// account cannot spend it.

func sideOf(market string, isYes bool) string {
	if isYes {
		return market
	}
	return pamm.GetMarket(market).NoId
}

// depositSide mints a pair for the provider and deposits one side into the
// vault, so the router holds that side as vault inventory.
var depositSide = func(cur realm, who address, market string, isYes bool, amount int64) {
	testing.SetRealm(testing.NewUserRealm(who))
	fundRouter(amount)
	MintAndVault(cross(cur), market, amount, !isYes, who)
	testing.SetOriginSend(chain.NewCoins())
}

// splitFor gives a user a pair of shares as a paid MsgCall of the market
// realm's Split would.
var splitFor = func(cur realm, who address, market string, amount int64) {
	testing.SetRealm(testing.NewUserRealm(who))
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(pammAddr(), coins)
	testing.SetOriginSend(coins)
	pamm.Split(cross(cur), market, amount, who)
	testing.SetOriginSend(chain.NewCoins())
}

// checkProvider verifies Bob's units on one side and the vault inventory and
// router balance that back them.
func checkProvider(t *testing.T, market string, isYes bool, amount int64) {
	t.Helper()
	yesShares, noShares, _ := VaultState(market)
	yesUnits, noUnits, _ := PositionOf(market, bob())
	booked, units := noShares, noUnits
	if isYes {
		booked, units = yesShares, yesUnits
	}
	eqUint(t, "router inventory", shares.BalanceOf(routerAddr(), sideOf(market, isYes)), amount)
	eqUint(t, "vault inventory", booked, amount)
	eqUint(t, "provider units", units, amount)
}

// providerExits withdraws all of Bob's units on one side and checks that he
// receives the full inventory he deposited.
func providerExits(cur realm, t *testing.T, market string, isYes bool, amount int64) {
	t.Helper()
	id := sideOf(market, isYes)
	before := shares.BalanceOf(bob(), id)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, isYes, amount, bob())
	eqUint(t, "provider withdrawal", math.Sub(shares.BalanceOf(bob(), id), before), amount)
}

func TestDepositTakesTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Caller's deposit", 0)
	noId := pamm.GetMarket(market).NoId
	depositSide(cur, bob(), market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "deposit without shares", func() {
		DepositToVault(cross(cur), market, false, 100_000, dave())
	})
	_, daveUnits, _ := PositionOf(market, dave())
	eqUint(t, "attacker units", daveUnits, 0)
	eqUint(t, "attacker shares", shares.BalanceOf(dave(), noId), 0)
	checkProvider(t, market, false, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	DepositToVault(cross(cur), market, false, 10_000, carol())
	_, carolUnits, _ := PositionOf(market, carol())
	eqUint(t, "depositor units", carolUnits, 10_000)
	eqUint(t, "depositor shares", shares.BalanceOf(carol(), noId), 0)
	eqUint(t, "router inventory", shares.BalanceOf(routerAddr(), noId), 110_000)
	providerExits(cur, t, market, false, 100_000)
}

func TestWithdrawRedeemsTheCallersPosition(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Caller's withdrawal", 0)
	noId := pamm.GetMarket(market).NoId
	depositSide(cur, bob(), market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "withdraw without a position", func() {
		WithdrawFromVault(cross(cur), market, false, 100_000, dave())
	})
	eqUint(t, "attacker shares", shares.BalanceOf(dave(), noId), 0)
	checkProvider(t, market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "withdraw before the cooldown", func() {
		WithdrawFromVault(cross(cur), market, false, 100_000, bob())
	})
	checkProvider(t, market, false, 100_000)

	ageDeposit(market, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	WithdrawFromVault(cross(cur), market, false, 100_000, bob())
	checkProvider(t, market, false, 0)
	eqUint(t, "provider shares", shares.BalanceOf(bob(), noId), 100_000)
}

func TestAskListsTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Caller's ask", 0)
	noId := pamm.GetMarket(market).NoId
	depositSide(cur, bob(), market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "ask without shares", func() {
		orderbook.DepositShares(cross(cur), market, false, 100_000, 9000, dave())
	})
	eqUint(t, "ask depth", orderbook.AskDepth(market, false, 9000), 0)
	checkProvider(t, market, false, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	orderbook.DepositShares(cross(cur), market, false, 10_000, 9000, carol())
	eqUint(t, "ask depth", orderbook.AskDepth(market, false, 9000), 10_000)
	eqUint(t, "seller shares", shares.BalanceOf(carol(), noId), 0)
	checkProvider(t, market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(carol()))
	orderbook.WithdrawFromPool(cross(cur), market, false, 9000, 0, carol())
	eqUint(t, "seller shares", shares.BalanceOf(carol(), noId), 10_000)
	providerExits(cur, t, market, false, 100_000)
}

func TestSellTakesTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Caller's sale", 1_000_000)
	noId := pamm.GetMarket(market).NoId
	depositSide(cur, bob(), market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "sell without shares", func() {
		Sell(cross(cur), market, false, 50_000, 0, dave())
	})
	if coinBalanceOf(dave()) != 0 {
		t.Fatalf("attacker collateral: %d", coinBalanceOf(dave()))
	}
	checkProvider(t, market, false, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	collateralOut, _ := Sell(cross(cur), market, false, 10_000, 0, carol())
	if collateralOut.IsZero() || coinBalanceOf(carol()) != math.ToInt64(collateralOut) {
		t.Fatalf("seller collateral: %d of %s", coinBalanceOf(carol()), collateralOut.String())
	}
	if !shares.BalanceOf(carol(), noId).Lt(math.I64(10_000)) {
		t.Fatal("the sell did not take the seller's shares")
	}
	eqUint(t, "router leftovers", shares.BalanceOf(routerAddr(), market), 0)
	checkProvider(t, market, false, 100_000)
	providerExits(cur, t, market, false, 100_000)
}

func TestSaleToABidTakesTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Caller's sale to a bid", 0)
	depositSide(cur, bob(), market, true, 100_000)
	placeBid(cur, t, market, alice(), 30_000, 5000)
	testing.SetOriginSend(chain.NewCoins())

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "sell to a bid without shares", func() {
		orderbook.SellToBid(cross(cur), market, true, 5000, 50_000, 0, dave(), 0)
	})
	if coinBalanceOf(dave()) != 0 {
		t.Fatalf("attacker collateral: %d", coinBalanceOf(dave()))
	}
	eqUint(t, "bid depth", orderbook.BidDepth(market, true, 5000), 30_000)
	checkProvider(t, market, true, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	orderbook.SellToBid(cross(cur), market, true, 5000, 10_000, 0, carol(), 0)
	if coinBalanceOf(carol()) != 5_000 {
		t.Fatalf("seller collateral: %d", coinBalanceOf(carol()))
	}
	eqUint(t, "seller shares", shares.BalanceOf(carol(), market), 0)
	eqUint(t, "bid depth", orderbook.BidDepth(market, true, 5000), 25_000)
	checkProvider(t, market, true, 100_000)
	providerExits(cur, t, market, true, 100_000)
}

// A sweep takes only the shares that its caller holds and the levels consume.
// A negative amount aborts before any level fills, and the largest int64 is an
// offer that sells only what the level takes.
func TestSweepSaleTakesTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Caller's sweep sale", 0)
	depositSide(cur, bob(), market, true, 100_000)
	placeBid(cur, t, market, alice(), 3_000, 5000)
	testing.SetOriginSend(chain.NewCoins())

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbortWith(t, "negative sweep sale", "VALIDATION sharesIn is negative", func() {
		orderbook.SweepBids(cross(cur), market, true, -1, 5000, 0, dave(), 0)
	})
	mustAbortWith(t, "negative sweep minimum", "VALIDATION minCollateralOut is negative", func() {
		orderbook.SweepBids(cross(cur), market, true, 6_000, 5000, -1, dave(), 0)
	})
	eqUint(t, "bid depth", orderbook.BidDepth(market, true, 5000), 3_000)
	checkProvider(t, market, true, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	got, used, _ := orderbook.SweepBids(cross(cur), market, true, 1<<63-1, 5000, 3_000, carol(), 0)
	eqUint(t, "sweep proceeds", got, 3_000)
	eqUint(t, "shares swept", used, 6_000)
	if coinBalanceOf(carol()) != 3_000 {
		t.Fatalf("seller collateral: %d", coinBalanceOf(carol()))
	}
	eqUint(t, "seller shares", shares.BalanceOf(carol(), market), 4_000)
	eqUint(t, "bid depth", orderbook.BidDepth(market, true, 5000), 0)
	checkProvider(t, market, true, 100_000)

	// The level fills before the transfer of the caller's shares aborts, and
	// revive keeps that fill, so no later step reads the book.
	placeBid(cur, t, market, alice(), 3_000, 5000)
	testing.SetOriginSend(chain.NewCoins())
	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbortWith(t, "sweep sale without shares", "transfer exceeds balance", func() {
		orderbook.SweepBids(cross(cur), market, true, 6_000, 5000, 0, dave(), 0)
	})
	if coinBalanceOf(dave()) != 0 {
		t.Fatalf("attacker collateral: %d", coinBalanceOf(dave()))
	}
	checkProvider(t, market, true, 100_000)
	providerExits(cur, t, market, true, 100_000)
}

func TestMergeTakesTheCallersPair(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Caller's merge", 0)
	m := pamm.GetMarket(market)
	depositSide(cur, bob(), market, true, 100_000)

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "merge without a pair", func() {
		pamm.Merge(cross(cur), market, 10_000, dave())
	})
	if coinBalanceOf(dave()) != 0 {
		t.Fatalf("attacker collateral: %d", coinBalanceOf(dave()))
	}
	checkProvider(t, market, true, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	merged, _ := pamm.Merge(cross(cur), market, 4_000, carol())
	eqUint(t, "pairs merged", merged, 4_000)
	if coinBalanceOf(carol()) != 4_000 {
		t.Fatalf("merger collateral: %d", coinBalanceOf(carol()))
	}
	eqUint(t, "merger YES", shares.BalanceOf(carol(), m.Id), 6_000)
	eqUint(t, "merger NO", shares.BalanceOf(carol(), m.NoId), 6_000)
	checkProvider(t, market, true, 100_000)
	providerExits(cur, t, market, true, 100_000)
}
