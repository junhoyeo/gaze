package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/orderbook"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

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

// splitFor gives a user a pair of shares as two MsgCalls would: a paid deposit
// into the market realm, then the split.
var splitFor = func(cur realm, who address, market string, amount int64) {
	testing.SetRealm(testing.NewUserRealm(who))
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(pammAddr(), coins)
	testing.SetOriginSend(coins)
	pamm.Deposit(cross(cur), amount)
	testing.SetOriginSend(chain.NewCoins())
	pamm.Split(cross(cur), market, math.I64(amount), who)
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
	WithdrawFromVault(cross(cur), market, isYes, math.I64(amount), bob())
	eqUint(t, "provider withdrawal", math.Sub(shares.BalanceOf(bob(), id), before), amount)
}

func TestMulticallDepositTakesTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Multicall deposit", 0)
	noId := pamm.GetMarket(market).NoId
	depositSide(cur, bob(), market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "deposit without shares", func() {
		Multicall(cross(cur), []Op{{Kind: "deposit", MarketId: market, Amount: math.I64(100_000)}}, dave())
	})
	_, daveUnits, _ := PositionOf(market, dave())
	eqUint(t, "attacker units", daveUnits, 0)
	eqUint(t, "attacker shares", shares.BalanceOf(dave(), noId), 0)
	checkProvider(t, market, false, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	Multicall(cross(cur), []Op{{Kind: "deposit", MarketId: market, Amount: math.I64(10_000)}}, carol())
	_, carolUnits, _ := PositionOf(market, carol())
	eqUint(t, "depositor units", carolUnits, 10_000)
	eqUint(t, "depositor shares", shares.BalanceOf(carol(), noId), 0)
	eqUint(t, "router inventory", shares.BalanceOf(routerAddr(), noId), 110_000)
	providerExits(cur, t, market, false, 100_000)
}

func TestMulticallWithdrawRedeemsTheCallersPosition(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Multicall withdraw", 0)
	noId := pamm.GetMarket(market).NoId
	depositSide(cur, bob(), market, false, 100_000)
	withdraw := []Op{{Kind: "withdraw", MarketId: market, Amount: math.I64(100_000)}}

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "withdraw without a position", func() { Multicall(cross(cur), withdraw, dave()) })
	eqUint(t, "attacker shares", shares.BalanceOf(dave(), noId), 0)
	checkProvider(t, market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "withdraw before the cooldown", func() { Multicall(cross(cur), withdraw, bob()) })
	checkProvider(t, market, false, 100_000)

	ageDeposit(market, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	Multicall(cross(cur), withdraw, bob())
	checkProvider(t, market, false, 0)
	eqUint(t, "provider shares", shares.BalanceOf(bob(), noId), 100_000)
}

func TestMulticallAskListsTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Multicall ask", 0)
	noId := pamm.GetMarket(market).NoId
	depositSide(cur, bob(), market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "ask without shares", func() {
		Multicall(cross(cur), []Op{{Kind: "ask", MarketId: market, Amount: math.I64(100_000), PriceBps: 9000}}, dave())
	})
	eqUint(t, "ask depth", orderbook.AskDepth(market, false, 9000), 0)
	checkProvider(t, market, false, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	Multicall(cross(cur), []Op{{Kind: "ask", MarketId: market, Amount: math.I64(10_000), PriceBps: 9000}}, carol())
	eqUint(t, "ask depth", orderbook.AskDepth(market, false, 9000), 10_000)
	eqUint(t, "seller shares", shares.BalanceOf(carol(), noId), 0)
	checkProvider(t, market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(carol()))
	orderbook.WithdrawFromPool(cross(cur), market, false, 9000, zero(), carol())
	eqUint(t, "seller shares", shares.BalanceOf(carol(), noId), 10_000)
	providerExits(cur, t, market, false, 100_000)
}

func TestMulticallSellTakesTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Multicall sell", 1_000_000)
	noId := pamm.GetMarket(market).NoId
	depositSide(cur, bob(), market, false, 100_000)

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "sell without shares", func() {
		Multicall(cross(cur), []Op{{Kind: "sell", MarketId: market, Amount: math.I64(50_000), MinOut: zero()}}, dave())
	})
	if coinBalanceOf(dave()) != 0 {
		t.Fatalf("attacker collateral: %d", coinBalanceOf(dave()))
	}
	checkProvider(t, market, false, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	_, collateralOut := Multicall(cross(cur), []Op{
		{Kind: "sell", MarketId: market, Amount: math.I64(10_000), MinOut: zero()},
	}, carol())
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

func TestMulticallSellBidTakesTheCallersShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Multicall sell bid", 0)
	depositSide(cur, bob(), market, true, 100_000)
	placeBid(cur, t, market, alice(), 30_000, 5000)
	testing.SetOriginSend(chain.NewCoins())

	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "sell to a bid without shares", func() {
		Multicall(cross(cur), []Op{{Kind: "sellBid", MarketId: market, BuyYes: true, Amount: math.I64(50_000), PriceBps: 5000}}, dave())
	})
	if coinBalanceOf(dave()) != 0 {
		t.Fatalf("attacker collateral: %d", coinBalanceOf(dave()))
	}
	eqUint(t, "bid depth", orderbook.BidDepth(market, true, 5000), 30_000)
	checkProvider(t, market, true, 100_000)

	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	Multicall(cross(cur), []Op{{Kind: "sellBid", MarketId: market, BuyYes: true, Amount: math.I64(10_000), PriceBps: 5000}}, carol())
	if coinBalanceOf(carol()) != 5_000 {
		t.Fatalf("seller collateral: %d", coinBalanceOf(carol()))
	}
	eqUint(t, "seller shares", shares.BalanceOf(carol(), market), 0)
	eqUint(t, "bid depth", orderbook.BidDepth(market, true, 5000), 25_000)
	checkProvider(t, market, true, 100_000)
	providerExits(cur, t, market, true, 100_000)
}

// TestMulticallRefusesPaidOperations checks that Multicall takes no payment:
// the buy, split, bid, and fillAsk operations abort as unknown operations, even
// when the message reports coins, and the router keeps its balance.
func TestMulticallRefusesPaidOperations(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Multicall paid kinds", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	before := routerBalance()
	for _, kind := range []string{"buy", "split", "bid", "fillAsk"} {
		mustAbortWith(t, "Multicall "+kind, "NOT_FOUND unknown multicast operation", func() {
			Multicall(cross(cur), []Op{{Kind: kind, MarketId: market, BuyYes: true,
				Amount: math.I64(10_000), MinOut: zero(), PriceBps: 4000}}, bob())
		})
	}
	testing.SetOriginSend(chain.NewCoins())
	if after := routerBalance(); after != before {
		t.Fatalf("router balance moved from %d to %d", before, after)
	}
}
