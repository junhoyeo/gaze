package router

import (
	"strconv"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/orderbook"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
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
	yesVault, noVault, ammLp := ProvideLiquidity(cross(cur), marketId, 100_000,
		10_000, 20_000, 0, 0, 0,
		bob(), 0)
	checkFreeReserve(t, "ProvideLiquidity")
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
	if !shares.BalanceOf(bob(), amm.LpId(poolOf(marketId))).Eq(ammLp) {
		t.Fatal("recipient did not receive the minted LP tokens")
	}
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken")
	}
}

// Use the actual market id derivation to cover both canonical token orders.
var bootstrapOrdered = func(cur realm, t *testing.T, yesFirst bool) string {
	for i := 0; i < 32; i++ {
		desc := "Skewed reserve market " + strconv.Itoa(i)
		id := pamm.GetMarketId(alice(), desc, alice(), Denom)
		if (id < pamm.GetNoId(id)) == yesFirst {
			return bootstrap(cur, t, desc, 1_000_000)
		}
	}
	t.Fatal("could not find requested token order")
	return ""
}

func TestSkewedPoolPricesAndLiquidityRefunds(cur realm, t *testing.T) {
	resetRealm()
	for _, yesFirst := range []bool{true, false} {
		market := bootstrapOrdered(cur, t, yesFirst)
		noId := pamm.GetMarket(market).NoId
		testing.SetRealm(testing.NewUserRealm(alice()))
		fundRouter(80_000)
		Buy(cross(cur), market, true, 80_000, 0, alice())
		for _, buyYes := range []bool{true, false} {
			id := noId
			if buyYes {
				id = market
			}
			before := shares.BalanceOf(alice(), id)
			order := math.I64(20_000)
			quoted, _ := QuoteBuy(market, buyYes, order)
			full := QuoteBootstrapBuy(market, buyYes, order)
			fundRouter(20_000)
			_, source := Buy(cross(cur), market, buyYes, math.ToInt64(order), 0, alice())
			received := math.Sub(shares.BalanceOf(alice(), id), before)
			if source != "amm" || !full.UsesAmm || !full.Shares.Eq(received) || !quoted.Eq(received) {
				t.Fatalf("quotes disagree with delivery: YES first %v, buy YES %v", yesFirst, buyYes)
			}
		}
		yesBefore, noBefore := ammReserve(market, true), ammReserve(market, false)
		want := math.ToInt64(math.MulDiv(noBefore, math.I64(math.BPS), math.Add(yesBefore, noBefore)))
		if want <= 5000 || GetMarketSummary(market).PriceBps != want {
			t.Fatalf("incorrect YES spot for token order %v", yesFirst)
		}
		// No TWAP before the bootstrap checkpoint is MinTwapInterval old. Then
		// the window of the idle pool gives the YES price for either token order.
		if TwapPriceBps(market) != 0 {
			t.Fatal("a price before the first window")
		}
		warmUp()
		if TwapPriceBps(market) != want || UpdateTwap(cross(cur), market) != want {
			t.Fatalf("incorrect idle YES TWAP for token order %v", yesFirst)
		}

		testing.SetRealm(testing.NewUserRealm(bob()))
		fundRouter(100_000)
		_, _, lp := ProvideLiquidity(cross(cur), market, 100_000,
			10_000, 20_000, 60_000, 0, 0, carol(), 0)
		usedYes := math.Sub(ammReserve(market, true), yesBefore)
		usedNo := math.Sub(ammReserve(market, false), noBefore)
		if usedYes.Eq(usedNo) || !shares.BalanceOf(carol(), amm.LpId(poolOf(market))).Eq(lp) {
			t.Fatal("expected an asymmetric LP deposit credited to the recipient")
		}
		eqUint(t, "YES returned plus used", math.Add(shares.BalanceOf(carol(), market), usedYes), 90_000)
		eqUint(t, "NO returned plus used", math.Add(shares.BalanceOf(carol(), noId), usedNo), 80_000)
		eqUint(t, "router YES inventory", shares.BalanceOf(routerAddr(), market), 10_000)
		eqUint(t, "router NO inventory", shares.BalanceOf(routerAddr(), noId), 20_000)
	}
}

// TestProvideLiquidityBounds covers the bound on the AMM part: the shares that
// the AMM does not take come back to the recipient.
func TestProvideLiquidityBounds(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Provide liquidity bounds", 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	ProvideLiquidity(cross(cur), marketId, 100_000, 10_000,
		10_000, 30_000, 0, 0, bob(), 0)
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
	kept, vaultUnits := MintAndVault(cross(cur), marketId, 50_000, true, bob())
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
	orderbook.CreateBidPool(cross(cur), marketId, 100, false, 3000, carol())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(50_000)
	kept, recovered := MintAndSellOther(cross(cur), marketId, 50_000, true, 2500,
		bob(), 0)
	checkFreeReserve(t, "MintAndSellOther")
	eqUint(t, "kept shares", kept, 50_000)
	if recovered.IsZero() {
		t.Fatal("the opposite side recovered nothing")
	}
	eqUint(t, "bob yes", shares.BalanceOf(bob(), marketId), 50_000)
	// The book took the first thirty three shares for a hundred collateral.
	eqUint(t, "bid level left", orderbook.BidDepth(marketId, false, 3000), 0)
}

// TestEachVaultSideSellsOnlyItsOwnInventory covers the separation of the two
// vault sides (VAULT-SPEC D1, D2): no call merges them, so each side sells only
// to buyers of its token and only its providers earn from it. Bob deposits
// 100,000 NO and Carol 40,000 YES. At 5050 a buyer pays 20,200 for all but the
// floor share of Carol's YES, 39,999 shares, and another 20,200 for 40,000 of
// Bob's NO; Carol earns the YES sale and Bob the NO sale, and each withdraws
// what its side has left.
func TestEachVaultSideSellsOnlyItsOwnInventory(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Separate vault sides", 1_000_000)
	warmUp()

	// Bob deposits NO and Carol deposits YES.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	MintAndVault(cross(cur), marketId, 100_000, true, bob())
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundRouter(40_000)
	MintAndVault(cross(cur), marketId, 40_000, false, carol())

	// 39,999 shares at 5050 cost 20,199.495, invoiced at 20,200; 40,000 cost
	// exactly 20,200.
	if paid := buyFromVault(cur, marketId, true, math.I64(39_999)); paid != 20_200 {
		t.Fatalf("the YES buy paid %d", paid)
	}
	if paid := buyFromVault(cur, marketId, false, math.I64(40_000)); paid != 20_200 {
		t.Fatalf("the NO buy paid %d", paid)
	}
	vYes, vNo, _ := VaultState(marketId)
	eqUint(t, "vault YES", vYes, 1)
	eqUint(t, "vault NO", vNo, 60_000)
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken after the sales")
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	noOut, _ := WithdrawFromVault(cross(cur), marketId, false, 100_000, bob())
	eqUint(t, "NO returned", noOut, 60_000)
	eqUint(t, "NO side proceeds", ClaimProceeds(cross(cur), marketId, bob()), 20_200)
	testing.SetRealm(testing.NewUserRealm(carol()))
	ageDeposit(marketId, carol())
	yesOut, _ := WithdrawFromVault(cross(cur), marketId, true, 40_000, carol())
	eqUint(t, "YES returned", yesOut, 1)
	eqUint(t, "YES side proceeds", ClaimProceeds(cross(cur), marketId, carol()), 20_200)
	noId := pamm.GetMarket(marketId).NoId
	eqUint(t, "router YES", shares.BalanceOf(routerAddr(), marketId), 0)
	eqUint(t, "router NO", shares.BalanceOf(routerAddr(), noId), 0)
}

// TestWithdrawalCooldown covers the cooldown that keeps a fresh deposit from
// being withdrawn at once.
func TestWithdrawalCooldown(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Cooldown market", 1_000_000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, 100_000, 0, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, math.ToInt64(bought), bob())

	// A fresh deposit cannot be withdrawn.
	mustAbort(t, "withdraw before the cooldown", func() {
		WithdrawFromVault(cross(cur), marketId, true, math.ToInt64(bought), bob())
	})
	remaining := WithdrawCooldownRemaining(marketId, bob())
	if remaining <= 0 {
		t.Fatalf("cooldown remaining: %d", remaining)
	}

	// After the cooldown it can.
	ageDeposit(marketId, bob())
	withdrawn, _ := WithdrawFromVault(cross(cur), marketId, true, math.ToInt64(bought), bob())
	if !withdrawn.Eq(bought) {
		t.Fatalf("withdrawn %s of %s", withdrawn.String(), bought.String())
	}
}

// checkCooldown fails unless the view reports left seconds of the provider's
// cooldown and a withdrawal and a claim agree with it: both abort while
// seconds are left.
var checkCooldown = func(cur realm, t *testing.T, market string, who address, left int64) {
	t.Helper()
	if got := WithdrawCooldownRemaining(market, who); got != left {
		t.Fatalf("cooldown remaining %d, want %d", got, left)
	}
	if left == 0 {
		return
	}
	testing.SetRealm(testing.NewUserRealm(who))
	mustAbortWith(t, "withdrawal in the cooldown", "WITHDRAWAL_TOO_SOON", func() {
		WithdrawFromVault(cross(cur), market, true, 1, who)
	})
	mustAbortWith(t, "claim in the cooldown", "WITHDRAWAL_TOO_SOON", func() {
		ClaimProceeds(cross(cur), market, who)
	})
}

// The cooldown of a deposit is fixed when it lands, by the close then
// scheduled (VAULT-SPEC D5): six hours for a deposit more than twelve hours
// before the close and twenty four hours for one inside the last twelve. A
// later early close does not change it, though the deposit then lies within
// twelve hours of the close. The view, withdrawals and claims follow the one
// rule of the stored cooldown.
func TestTheCooldownIsFixedWhenTheDepositLands(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Cooldown fixed at the deposit", 0)
	closeAt := pamm.GetMarket(market).Close

	// Bob deposits thirteen hours before the close, Carol eleven hours before.
	testing.SkipHeights((closeAt - 13*3600 - nowUnix()) / 5)
	depositSide(cur, bob(), market, true, 10_000)
	checkCooldown(cur, t, market, bob(), WithdrawCooldown)
	testing.SkipHeights(2 * 3600 / 5)
	depositSide(cur, carol(), market, true, 10_000)
	checkCooldown(cur, t, market, carol(), LateWithdrawCooldown)
	checkCooldown(cur, t, market, bob(), WithdrawCooldown-2*3600)

	// The resolver closes the market an hour later.
	testing.SkipHeights(3600 / 5)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	checkCooldown(cur, t, market, bob(), WithdrawCooldown-3*3600)
	checkCooldown(cur, t, market, carol(), LateWithdrawCooldown-3600)

	// Bob's six hours end one block later than this, and he withdraws then.
	testing.SkipHeights((WithdrawCooldown-3*3600)/5 - 1)
	checkCooldown(cur, t, market, bob(), 5)
	testing.SkipHeights(1)
	checkCooldown(cur, t, market, bob(), 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	out, _ := WithdrawFromVault(cross(cur), market, true, 10_000, bob())
	eqUint(t, "Bob's withdrawal", out, 10_000)
	checkCooldown(cur, t, market, carol(), LateWithdrawCooldown-3600-(WithdrawCooldown-3*3600))
}

// A deposit never ends a cooldown that is already running sooner: the
// position keeps the later of its running cooldown and the one the new deposit
// starts (VAULT-SPEC D5). Bob's first deposit is given eight hours left of a
// twenty four hour cooldown, more than the six hours his next deposit starts.
func TestALaterDepositDoesNotShortenTheCooldown(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Cooldown never shortened", 0)
	depositSide(cur, bob(), market, true, 10_000)
	p := getPositionIfAny(market, bob())
	p.LastDeposit = nowUnix() - 16*3600
	p.Cooldown = LateWithdrawCooldown
	checkCooldown(cur, t, market, bob(), 8*3600)
	testing.SkipHeights(1)
	depositSide(cur, bob(), market, true, 10_000)
	checkCooldown(cur, t, market, bob(), 8*3600-5)
	// Once the running cooldown has less left than a new deposit starts, the
	// new deposit's cooldown applies.
	testing.SkipHeights(7 * 3600 / 5)
	depositSide(cur, bob(), market, true, 10_000)
	checkCooldown(cur, t, market, bob(), WithdrawCooldown)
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
	sharesOut, source := Buy(cross(cur), marketId, true, 10_000, 0, bob())
	if source != "mint" {
		t.Fatalf("execution source: %s", source)
	}
	if !sharesOut.Eq(quote.Shares) {
		t.Fatalf("quote %s, execution %s", quote.Shares.String(), sharesOut.String())
	}

	// A near close market reports that the mint path is closed.
	testing.SetRealm(testing.NewUserRealm(alice()))
	nearMarket, _ := BootstrapMarket(cross(cur), "Quote near close", alice(), nowUnix()+3600,
		false, "30", 0, alice())
	quote = QuoteBootstrapBuy(nearMarket, true, math.I64(1_000))
	if quote.UsesMint || !quote.Remaining.Eq(math.I64(1_000)) {
		t.Fatalf("a near close quote used the mint path: %s", quote.Source)
	}
}

// TestQuoteSellWithBootstrap covers the quote of a sell: on unchanged inputs,
// the same block and pool state, the sale pays exactly the quoted collateral
// and swaps the quoted shares, and the seller keeps the shares the quote did
// not merge (VAULT-SPEC section 6).
func TestQuoteSellWithBootstrap(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote sell market", 1_000_000)
	noId := pamm.GetMarket(marketId).NoId

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	Buy(cross(cur), marketId, true, 100_000, 0, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	held := shares.BalanceOf(bob(), marketId)

	quote := QuoteSellWithBootstrap(marketId, true, held)
	if !quote.UsesAmm || quote.Source != "amm" || quote.SharesSwapped.IsZero() ||
		!quote.Collateral.Eq(QuoteSell(marketId, true, held)) {
		t.Fatalf("sell quote: %s collateral, %s swapped (%s)", quote.Collateral.String(),
			quote.SharesSwapped.String(), quote.Source)
	}
	coins, noHeld := coinBalanceOf(bob()), shares.BalanceOf(bob(), noId)
	testing.SetRealm(testing.NewUserRealm(bob()))
	out, source := Sell(cross(cur), marketId, true, math.ToInt64(held), 0, bob())
	if !out.Eq(quote.Collateral) || source != quote.Source || coinBalanceOf(bob())-coins != math.ToInt64(out) {
		t.Fatalf("sell quote %s (%s), execution %s (%s)", quote.Collateral.String(), quote.Source, out.String(),
			source)
	}
	// The unswapped YES and the swap's NO merge pair by pair; what is left of
	// either returns to the seller.
	leftYes := math.Sub(math.Sub(held, quote.SharesSwapped), out)
	leftNo := math.Sub(shares.BalanceOf(bob(), noId), noHeld)
	eqUint(t, "YES returned", shares.BalanceOf(bob(), marketId), math.ToInt64(leftYes))
	if !leftYes.IsZero() && !leftNo.IsZero() {
		t.Fatalf("the seller got back %s YES and %s NO, which would merge", leftYes.String(), leftNo.String())
	}
}

// TestQuoteSweeps covers the sweep quotes.
func TestQuoteSweeps(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote sweep market", 1_000_000)

	// A sell level at 4000 and a bid level at 3000.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(20_000)
	all, _ := Buy(cross(cur), marketId, true, 20_000, 0, bob())
	_ = all
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(50)
	orderbook.CreateBidPool(cross(cur), marketId, 50, true, 3000, alice())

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
	Buy(cross(cur), marketId, true, 50_000, 0, bob())

	summary := GetMarketSummary(marketId)
	if summary.MarketId != marketId || summary.Description != "Summary market" {
		t.Fatalf("summary: %s", summary.Description)
	}
	if summary.PriceBps < 1 || summary.PriceBps > 9999 {
		t.Fatalf("summary price: %d", summary.PriceBps)
	}
	// The TWAP has no window until the bootstrap checkpoint is MinTwapInterval
	// old, and the summary reports that as 0.
	if summary.TwapBps != 0 {
		t.Fatalf("summary twap before the first window: %d", summary.TwapBps)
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
	// The first window averages the idle pool since the buy.
	warmUp()
	if twap := GetMarketSummary(marketId).TwapBps; twap != summary.PriceBps {
		t.Fatalf("summary twap %d after the warm up, spot %d", twap, summary.PriceBps)
	}
}

// TestLiquidityBreakdown covers the breakdown view.
func TestLiquidityBreakdown(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Breakdown market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundBook(20)
	orderbook.CreateBidPool(cross(cur), marketId, 20, true, 3000, alice())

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
	orderbook.CreateBidPool(cross(cur), marketId, 10, true, 4000, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(20_000)
	MintAndVault(cross(cur), marketId, 20_000, true, bob())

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
