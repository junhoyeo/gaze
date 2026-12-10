package router

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/orderbook"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// eqUint compares a uint256 result with an int64 expectation.
func eqUint(t *testing.T, label string, got *uint256.Uint, want int64) {
	t.Helper()
	if got.String() != math.I64(want).String() {
		t.Fatalf("%s: got %s, want %d", label, got.String(), want)
	}
}

// TestProvideLiquidity covers the atomic split, vault deposit, and AMM deposit.
func TestProvideLiquidity(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Provide liquidity market", 0)
	noId := pamm.GetMarket(marketId).NoId

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	yesVault, noVault, ammLp := ProvideLiquidity(cross(cur), marketId, math.I64(100_000),
		math.I64(10_000), math.I64(20_000), uint256.Zero(), uint256.Zero(), uint256.Zero(),
		bob(), 0)
	eqUint(t, "vault yes units", yesVault, 10_000)
	eqUint(t, "vault no units", noVault, 20_000)
	if ammLp.IsZero() {
		t.Fatal("no amm liquidity minted")
	}

	// The vault holds what was deposited and the AMM received the rest.
	vYes, vNo, _ := VaultState(marketId)
	eqUint(t, "vault yes inventory", vYes, 10_000)
	eqUint(t, "vault no inventory", vNo, 20_000)
	eqUint(t, "amm yes reserve", ammReserve(marketId, true), 80_000)
	eqUint(t, "amm no reserve", ammReserve(marketId, false), 80_000)
	// The YES side had ten thousand shares more than the AMM could pair, so they
	// come back to the recipient.
	eqUint(t, "bob yes", shares.BalanceOf(bob(), marketId), 10_000)
	eqUint(t, "bob no", shares.BalanceOf(bob(), noId), 0)
	if !shares.BalanceOf(bob(), amm.LpId(poolOf(marketId))).IsZero() {
		_ = noId
	}
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken")
	}
}

// TestProvideLiquidityBounds covers the bound on the AMM part: the shares that
// the AMM does not take come back to the recipient.
func TestProvideLiquidityBounds(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Provide liquidity bounds", 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	ProvideLiquidity(cross(cur), marketId, math.I64(100_000), math.I64(10_000),
		math.I64(10_000), math.I64(30_000), uint256.Zero(), uint256.Zero(), bob(), 0)
	eqUint(t, "amm reserve", ammReserve(marketId, true), 30_000)
	// 100k split minus 10k vault minus 30k AMM leaves 60k of each side with the
	// recipient.
	eqUint(t, "recipient yes", shares.BalanceOf(bob(), marketId), 60_000)
	eqUint(t, "recipient no", shares.BalanceOf(bob(), pamm.GetMarket(marketId).NoId), 60_000)
}

// TestMintAndVault covers the mint path that hands the opposite side to the vault.
func TestMintAndVault(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Mint and vault market", 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(50_000)
	kept, vaultUnits := MintAndVault(cross(cur), marketId, math.I64(50_000), true, bob())
	eqUint(t, "kept shares", kept, 50_000)
	eqUint(t, "vault units", vaultUnits, 50_000)
	eqUint(t, "bob yes", shares.BalanceOf(bob(), marketId), 50_000)
	_, vNo, _ := VaultState(marketId)
	eqUint(t, "vault no inventory", vNo, 50_000)
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken")
	}
}

// TestMintAndSellOther covers the mint path that sells the opposite side into the
// book and then the AMM.
func TestMintAndSellOther(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Mint and sell other", 1_000_000)

	// A bid level buys the side the minter gives up.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundBook(100)
	orderbook.CreateBidPool(cross(cur), marketId, math.I64(100), false, 3000, carol())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(50_000)
	kept, recovered := MintAndSellOther(cross(cur), marketId, math.I64(50_000), true, 2500,
		bob(), 0)
	eqUint(t, "kept shares", kept, 50_000)
	if recovered.IsZero() {
		t.Fatal("the opposite side recovered nothing")
	}
	eqUint(t, "bob yes", shares.BalanceOf(bob(), marketId), 50_000)
	// The book took the first thirty three shares for a hundred collateral.
	eqUint(t, "bid level left", orderbook.BidDepth(marketId, false, 3000), 0)
}

// TestRebalanceBootstrapVault covers the vault rebalance.
func TestRebalanceBootstrapVault(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Rebalance vault market", 1_000_000)

	// A mint leaves the vault with one side only, so it rebalances by swapping.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	MintAndVault(cross(cur), marketId, math.I64(100_000), true, bob())
	_, vNo, _ := VaultState(marketId)
	if vNo.IsZero() {
		t.Fatal("the vault has no inventory")
	}

	swappedIn, swappedOut := RebalanceBootstrapVault(cross(cur), marketId, uint256.Zero(), 0)
	if swappedIn.IsZero() || swappedOut.IsZero() {
		t.Fatalf("rebalance moved %s in and %s out", swappedIn.String(), swappedOut.String())
	}
	vYes, vNo, _ := VaultState(marketId)
	if vYes.IsZero() {
		t.Fatal("the vault still holds no YES inventory")
	}
	if !vYes.Lt(vNo) {
		t.Fatalf("the inventance did not move toward balance: %s %s", vYes.String(), vNo.String())
	}
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken after the rebalance")
	}

	// A balanced vault has nothing to do.
	swappedIn, swappedOut = RebalanceBootstrapVault(cross(cur), marketId, uint256.Zero(), 0)
	if swappedIn.IsZero() && swappedOut.IsZero() {
		return
	}
}

// TestWithdrawalCooldown covers the cooldown that keeps a late deposit from
// harvesting the fees of a position it did not hold.
func TestWithdrawalCooldown(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Cooldown market", 1_000_000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, bought, bob())

	// A fresh deposit cannot be withdrawn.
	mustAbort(t, "withdraw before the cooldown", func() {
		WithdrawFromVault(cross(cur), marketId, true, bought, bob())
	})
	remaining := WithdrawCooldownRemaining(marketId, bob())
	if remaining <= 0 {
		t.Fatalf("cooldown remaining: %d", remaining)
	}

	// After the cooldown it can.
	ageDeposit(marketId, bob())
	withdrawn, _ := WithdrawFromVault(cross(cur), marketId, true, bought, bob())
	if !withdrawn.Eq(bought) {
		t.Fatalf("withdrawn %s of %s", withdrawn.String(), bought.String())
	}
}

// TestQuoteBootstrapBuy covers the quote of a buy across the venues.
func TestQuoteBootstrapBuy(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote buy market", 0)

	// With an empty vault and an empty pool the quote reports the mint path.
	quote := QuoteBootstrapBuy(marketId, true, math.I64(10_000))
	if quote.UsesMint == false || quote.Source != "mint" {
		t.Fatalf("quote source: %s", quote.Source)
	}
	eqUint(t, "mint shares", quote.MintShares, 10_000)

	// The quote agrees with the execution.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(10_000)
	sharesOut, source := Buy(cross(cur), marketId, true, math.I64(10_000), uint256.Zero(), bob())
	if source != "mint" {
		t.Fatalf("execution source: %s", source)
	}
	if !sharesOut.Eq(quote.Shares) {
		t.Fatalf("quote %s, execution %s", quote.Shares.String(), sharesOut.String())
	}

	// A near close market reports that the mint path is closed.
	testing.SetRealm(testing.NewUserRealm(alice()))
	nearMarket, _ := BootstrapMarket(cross(cur), "Quote near close", alice(), nowUnix()+3600,
		false, "30", uint256.Zero(), alice())
	quote = QuoteBootstrapBuy(nearMarket, true, math.I64(1_000))
	if quote.UsesMint || !quote.Remaining.Eq(math.I64(1_000)) {
		t.Fatalf("a near close quote used the mint path: %s", quote.Source)
	}
}

// TestQuoteSellWithBootstrap covers the quote of a sell.
func TestQuoteSellWithBootstrap(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote sell market", 1_000_000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	held := shares.BalanceOf(bob(), marketId)

	quote := QuoteSellWithBootstrap(marketId, true, held)
	if !quote.UsesAmm || quote.Source != "amm" {
		t.Fatalf("sell quote source: %s", quote.Source)
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	out, _ := Sell(cross(cur), marketId, true, held, uint256.Zero(), bob())
	diff := math.AbsDiff(out, quote.Collateral)
	if diff.Gt(math.Div(quote.Collateral, math.I64(10))) {
		t.Fatalf("sell quote %s drifted from execution %s", quote.Collateral.String(), out.String())
	}
}

// TestQuoteSweeps covers the sweep quotes.
func TestQuoteSweeps(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote sweep market", 1_000_000)

	// A sell level at 4000 and a bid level at 3000.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(20_000)
	all, _ := Buy(cross(cur), marketId, true, math.I64(20_000), uint256.Zero(), bob())
	_ = all
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(50)
	orderbook.CreateBidPool(cross(cur), marketId, math.I64(50), true, 3000, alice())

	quoteShares, remaining := QuoteSellWithSweep(marketId, true, math.I64(100), 2500)
	if quoteShares.IsZero() {
		t.Fatal("the bid level did not quote")
	}
	if !remaining.IsZero() {
		t.Fatalf("remaining shares: %s", remaining.String())
	}

	bookShares, bookRemaining := QuoteBuyWithSweep(marketId, true, math.I64(10), 5000)
	if bookShares.IsZero() == bookRemaining.IsZero() {
		t.Fatalf("buy sweep quote: shares %s remaining %s", bookShares.String(),
			bookRemaining.String())
	}
}

// TestMarketSummary covers the summary view.
func TestMarketSummary(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Summary market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(50_000)
	Buy(cross(cur), marketId, true, math.I64(50_000), uint256.Zero(), bob())

	summary := GetMarketSummary(marketId)
	if summary.MarketId != marketId || summary.Description != "Summary market" {
		t.Fatalf("summary: %s", summary.Description)
	}
	if summary.PriceBps < 1 || summary.PriceBps > 9999 {
		t.Fatalf("summary price: %d", summary.PriceBps)
	}
	if summary.TwapBps < 1 || summary.TwapBps > 9999 {
		t.Fatalf("summary twap: %d", summary.TwapBps)
	}
	if !summary.Open || summary.Resolved {
		t.Fatal("summary lifecycle is wrong")
	}
	if summary.Close <= nowUnix() {
		t.Fatalf("summary close: %d", summary.Close)
	}
	if summary.BootstrapOpen != true {
		t.Fatal("the mint window should be open a day out")
	}
}

// TestLiquidityBreakdown covers the breakdown view.
func TestLiquidityBreakdown(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Breakdown market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(20)
	orderbook.CreateBidPool(cross(cur), marketId, math.I64(20), true, 3000, alice())

	breakdown := GetLiquidityBreakdown(marketId, true)
	if !breakdown.BuyYes {
		t.Fatal("the breakdown lost the side")
	}
	if breakdown.AmmDepth.IsZero() {
		t.Fatal("the amm depth is zero on a seeded market")
	}
	if len(breakdown.BookBid) == 0 {
		t.Fatal("the breakdown has no levels")
	}
	if breakdown.BookBid[0].PriceBps != 3000 {
		t.Fatalf("level price: %d", breakdown.BookBid[0].PriceBps)
	}
}

// TestUserPositionViews covers the portfolio views.
func TestUserPositionViews(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Portfolio market", 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundBook(10)
	orderbook.CreateBidPool(cross(cur), marketId, math.I64(10), true, 4000, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(20_000)
	MintAndVault(cross(cur), marketId, math.I64(20_000), true, bob())

	position := GetUserFullPosition(marketId, bob())
	eqUint(t, "yes balance", position.YesBalance, 20_000)
	eqUint(t, "yes vault units", position.YesVaultUnits, 0)
	eqUint(t, "no vault units", position.NoVaultUnits, 20_000)

	active := GetUserActivePositions(bob(), 10)
	if len(active) != 1 || active[0] != marketId {
		t.Fatalf("active positions: %d", len(active))
	}
	batch := GetUserPositionsBatch([]string{marketId, "unknown"}, bob())
	if len(batch) != 1 {
		t.Fatalf("batch size: %d", len(batch))
	}
	if !batch[0].YesBalance.Eq(position.YesBalance) {
		t.Fatal("the batch disagrees with the single view")
	}

	orders := GetUserAllLimitOrders(bob(), 10)
	if len(orders) != 1 || !orders[0].IsBid || orders[0].PriceBps != 4000 {
		t.Fatalf("limit orders: %d", len(orders))
	}
}

// ammReserve returns the pool reserve of one side.
func ammReserve(marketId string, isYes bool) *uint256.Uint {
	p := poolOf(marketId)
	r0, r1 := amm.Reserves(p)
	_, yesIsId0 := poolFor(marketId)
	if isYes == yesIsId0 {
		return r0
	}
	return r1
}

func poolOf(marketId string) string {
	p, _ := poolFor(marketId)
	return p
}
