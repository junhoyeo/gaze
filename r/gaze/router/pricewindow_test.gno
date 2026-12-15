package router

import (
	"chain"
	"testing"

	poolmath "gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// Tests of the vault's offer (VAULT-SPEC D7, section 7). A vault side sells at
// its high over the pool's window, the last 1,800 seconds including the
// current reserves, plus half the spread and capped at par, and only while the
// least reserve of either side over the window covers all the shares it offers.
// Quotes and fills use the same rule and invoice whole shares rounded up.

// windowOf returns the window of a market's pool (amm.VaultWindow): the YES
// high and low in basis points, the least reserve and whether it is ready.
func windowOf(market string) (int64, int64, *uint256.Uint, bool) {
	poolId, _ := poolFor(market)
	return amm.VaultWindow(poolId)
}

// windowExpiry returns the first block time at which the window no longer
// holds a state the pool held at seen: the window reads whole intervals of
// WindowInterval seconds, so the state stays in it for more than WindowSeconds
// and at most one interval longer.
func windowExpiry(seen int64) int64 {
	return (seen/poolmath.WindowInterval + poolmath.WindowSlots) * poolmath.WindowInterval
}

// skipTo advances the chain to the first block at or after at.
func skipTo(at int64) {
	if at > nowUnix() {
		testing.SkipHeights((at - nowUnix() + 4) / 5)
	}
}

// vaultBuy has who pay collateral for one side, and returns the shares the
// vault sold, the collateral its providers earned and the source of the buy.
var vaultBuy = func(cur realm, market string, who address, isYes bool, collateral int64) (*uint256.Uint, *uint256.Uint, string) {
	side := getVault(market).side(isYes)
	total, earned := side.total.Clone(), side.collateral.Clone()
	pay(cur, who, collateral)
	_, source := Buy(cross(cur), market, isYes, collateral, 0, who)
	testing.SetOriginSend(chain.NewCoins())
	return math.Sub(total, side.total), math.Sub(side.collateral, earned), source
}

// The vault sells a side only once its pool has held liquidity on both sides
// for a full window, 1,800 seconds (VAULT-SPEC D7). Before that it offers
// nothing, its quotes and its depth in the breakdown are zero, buys go to the
// AMM and the mint path, and sales through the pool work. One block before the
// window is full it still offers nothing, and at the full window it sells. A
// pool that never had liquidity never offers.
func TestTheVaultSellsNothingUntilThePoolHasAFullWindow(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "First window", 1_000_000)
	start := nowUnix()
	depositSide(cur, bob(), market, true, 100_000)
	depositSide(cur, carol(), market, false, 100_000)
	splitFor(cur, dave(), market, 10_000)

	refused := func(label string) {
		t.Helper()
		if _, _, _, ready := windowOf(market); ready {
			t.Fatalf("%s: the window is ready", label)
		}
		for _, isYes := range []bool{true, false} {
			if quote := QuoteBootstrapBuy(market, isYes, math.I64(10_000)); !quote.VaultShares.IsZero() {
				t.Fatalf("%s: the vault quoted %s shares", label, quote.VaultShares.String())
			}
			if b := GetLiquidityBreakdown(market, isYes); !b.VaultDepth.IsZero() || b.EffectiveBps != 0 {
				t.Fatalf("%s: the breakdown reports %s at %d", label, b.VaultDepth.String(), b.EffectiveBps)
			}
		}
	}
	refused("at bootstrap")
	yesD, noD, _ := VaultState(market)
	pay(cur, alice(), 10_000)
	if _, source := Buy(cross(cur), market, true, 10_000, 0, alice()); source != "amm" {
		t.Fatalf("a small buy at bootstrap went to %s", source)
	}
	// A buy past the pool's price impact ceiling mints and deposits YES for the
	// buyer; the vault sells no NO.
	pay(cur, alice(), 400_000)
	if _, source := Buy(cross(cur), market, false, 400_000, 0, alice()); source != "mint" {
		t.Fatalf("a large buy at bootstrap went to %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	if y, n, _ := VaultState(market); !y.Eq(math.Add(yesD, math.I64(400_000))) || !n.Eq(noD) {
		t.Fatalf("vault YES %s NO %s after the buys", y.String(), n.String())
	}
	// A sale goes through the pool, which needs no window.
	testing.SetRealm(testing.NewUserRealm(dave()))
	if _, source := Sell(cross(cur), market, true, 5_000, 0, dave()); source != "amm" {
		t.Fatalf("a sale at bootstrap went to %s", source)
	}

	testing.SkipHeights(MinTwapInterval/5 - 1)
	refused("one block before the window")
	testing.SkipHeights(1)
	if nowUnix()-start != MinTwapInterval {
		t.Fatalf("%d seconds after bootstrap", nowUnix()-start)
	}
	if sold, _, source := vaultBuy(cur, market, erin(), true, 10_000); source != "otc" || sold.IsZero() {
		t.Fatalf("a buy at the full window went to %s", source)
	}

	// A market whose pool never had liquidity never offers.
	empty := bootstrap(cur, t, "No pool liquidity", 0)
	depositSide(cur, bob(), empty, true, 10_000)
	warmUp()
	warmUp()
	if _, offered := vaultOffer(empty, true); !offered.IsZero() {
		t.Fatalf("a pool without liquidity offers %s", offered.String())
	}
}

// The window includes the pool's current reserves, so an idle pool keeps a
// ready window: after a day without a call the vault still sells at the pool's
// price, the price that held over the whole gap (VAULT-SPEC D7). The TWAP has
// no checkpoint in its range then and reads 0; it does not decide whether the
// vault sells.
func TestTheVaultKeepsSellingAcrossAnIdleGap(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(1_000_000)
	market, _ := BootstrapMarket(cross(cur), "Idle gap", alice(), nowUnix()+30*86400, false, "30", 1_000_000,
		alice())
	testing.SetOriginSend(chain.NewCoins())
	depositSide(cur, bob(), market, true, 300_000)
	testing.SkipHeights(17_280)
	if p := TwapPriceBps(market); p != 0 {
		t.Fatalf("TWAP %d a day after the last checkpoint", p)
	}
	if price, offered := vaultOffer(market, true); price != 5050 || !offered.Eq(math.I64(299_999)) {
		t.Fatalf("the vault offers %s at %d after the gap", offered.String(), price)
	}
	// 50,500 buys exactly 100,000 YES at 5050.
	sold, earned, source := vaultBuy(cur, market, erin(), true, 50_500)
	if source != "otc" || !sold.Eq(math.I64(100_000)) || !earned.Eq(math.I64(50_500)) {
		t.Fatalf("the buy after the gap sold %s for %s (%s)", sold.String(), earned.String(), source)
	}
}

// A vault side sells at its high over the pool's window plus half the spread
// (VAULT-SPEC D7): the YES side at the YES high, rounded up, and the NO side at
// 10000 minus the YES low. Dave lifts YES through the pool and keeps it. In the
// next block the YES side sells at the lifted price plus half its spread, and
// the NO side at 5050: the window still holds the state at even odds, NO's
// high. The least reserve of the window is the YES reserve after the lift. Each
// fill takes the whole shares the collateral affords, its invoice rounds up to
// the whole collateral, and the side's providers earn it.
func TestTheVaultOffersEachSideAtItsWindowHigh(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Window high", 1_000_000)
	depositSide(cur, bob(), market, true, 300_000)
	depositSide(cur, carol(), market, false, 300_000)
	splitFor(cur, dave(), market, 400_000)
	swapChunks(cur, dave(), market, false, math.I64(400_000))
	testing.SkipHeights(1)
	high, low, depth, ready := windowOf(market)
	spot := yesSpot(market)
	t.Logf("after the lift: spot %d, YES high %d, YES low %d, depth %s", spot, high, low, depth.String())
	if !ready || spot < 6500 || high < spot || high > spot+1 || low != 5000 {
		t.Fatalf("window: high %d, low %d, spot %d", high, low, spot)
	}
	if !depth.Eq(ammReserve(market, true)) {
		t.Fatalf("depth %s, YES reserve %s", depth.String(), ammReserve(market, true).String())
	}
	for _, c := range []struct {
		isYes bool
		high  int64
	}{{true, high}, {false, math.BPS - low}} {
		price := buyPrice(c.high)
		side := getVault(market).side(c.isYes)
		if b := GetLiquidityBreakdown(market, c.isYes); b.EffectiveBps != price || !b.VaultDepth.Eq(side.forSale()) {
			t.Fatalf("YES side %v: the breakdown reports %s at %d, the offer is %s at %d", c.isYes,
				b.VaultDepth.String(), b.EffectiveBps, side.forSale().String(), price)
		}
		sold, earned, source := vaultBuy(cur, market, erin(), c.isYes, 20_001)
		fill := sharesForCollateral(math.I64(20_001), price)
		t.Logf("YES side %v: %s shares at %d for %s", c.isYes, sold.String(), price, earned.String())
		if source != "otc" || !sold.Eq(fill) || !earned.Eq(math.I64(20_001)) {
			t.Fatalf("YES side %v sold %s for %s (%s), want %s for 20001", c.isYes, sold.String(),
				earned.String(), source, fill.String())
		}
		// The invoice is at least the shares at the price and less than one unit more.
		exact := math.Mul(fill, math.I64(price))
		if math.Mul(earned, math.I64(math.BPS)).Lt(exact) ||
			!math.Mul(math.Sub(earned, math.I64(1)), math.I64(math.BPS)).Lt(exact) {
			t.Fatalf("YES side %v: invoice %s for %s shares at %d", c.isYes, earned.String(), fill.String(), price)
		}
	}
	if price, _ := vaultOffer(market, false); price != 5050 {
		t.Fatalf("NO offer %d", price)
	}
}

// The window records every change of the pool with the state before and after
// it, including changes earlier in the same block (VAULT-SPEC D7). After Dave
// sells YES into the pool, a YES buy in the same block still pays even odds
// plus half the spread, the YES high, though the spot is far lower; a NO buy
// pays the raised NO price. After Dave buys YES back above even odds through
// the pool, a YES buy in the same block pays the raised YES price at once.
func TestTradesEarlierInTheBlockCountInTheWindow(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Trades in the block", 1_000_000)
	depositSide(cur, bob(), market, true, 300_000)
	depositSide(cur, carol(), market, false, 300_000)
	splitFor(cur, dave(), market, 600_000)
	swapChunks(cur, dave(), market, true, math.I64(300_000))
	spot := yesSpot(market)
	high, low, _, _ := windowOf(market)
	if spot > 4500 || high != 5000 || low > spot {
		t.Fatalf("after the sale: spot %d, YES high %d, low %d", spot, high, low)
	}
	for _, c := range []struct {
		isYes bool
		price int64
	}{{true, buyPrice(5000)}, {false, buyPrice(math.BPS - low)}} {
		sold, earned, _ := vaultBuy(cur, market, erin(), c.isYes, 20_001)
		if !sold.Eq(sharesForCollateral(math.I64(20_001), c.price)) || !earned.Eq(math.I64(20_001)) {
			t.Fatalf("YES side %v sold %s for %s at %d", c.isYes, sold.String(), earned.String(), c.price)
		}
	}

	swapChunks(cur, dave(), market, false, math.I64(700_000))
	spot = yesSpot(market)
	high, _, _, _ = windowOf(market)
	if spot < 5500 || high < spot || high > spot+1 {
		t.Fatalf("after the buy back: spot %d, YES high %d", spot, high)
	}
	sold, _, _ := vaultBuy(cur, market, erin(), true, 20_001)
	if price, _ := vaultOffer(market, true); price != buyPrice(high) ||
		!sold.Eq(sharesForCollateral(math.I64(20_001), buyPrice(high))) {
		t.Fatalf("the YES side sold %s at %d after the raise to %d", sold.String(), price, high)
	}
}

// The window holds a high for its whole length (VAULT-SPEC D7). After Dave
// lifts YES through the pool and sells it back in the next block, the YES offer
// stays at the lifted price, though the spot is back near even odds, until the
// interval holding the lifted state leaves the window: more than 1,800 seconds
// and at most one 150-second interval later. Then it is the price of the
// current state.
func TestTheOfferKeepsTheHighUntilItLeavesTheWindow(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "High expiry", 1_000_000)
	depositSide(cur, bob(), market, true, 300_000)
	splitFor(cur, dave(), market, 400_000)
	yesGot := swapChunks(cur, dave(), market, false, math.I64(400_000))
	lifted, _ := vaultOffer(market, true)
	testing.SkipHeights(1)
	// The first swap back records the lifted state as the state before it.
	seen := nowUnix()
	swapChunks(cur, dave(), market, true, yesGot)
	if spot := yesSpot(market); spot > 5100 || lifted <= buyPrice(5100) {
		t.Fatalf("lifted offer %d, spot %d after the swap back", lifted, spot)
	}
	if price, _ := vaultOffer(market, true); price != lifted {
		t.Fatalf("the offer fell from %d to %d with the spot", lifted, price)
	}
	expiry := windowExpiry(seen)
	if expiry-seen <= poolmath.WindowSeconds || expiry-seen > poolmath.WindowSeconds+poolmath.WindowInterval {
		t.Fatalf("the lifted state would leave the window %d seconds after it was seen", expiry-seen)
	}
	skipTo(expiry - 5)
	if price, _ := vaultOffer(market, true); price != lifted {
		t.Fatalf("%d seconds after the lift: offer %d, lifted %d", nowUnix()-seen, price, lifted)
	}
	testing.SkipHeights(1)
	high, _, _, _ := windowOf(market)
	price, _ := vaultOffer(market, true)
	t.Logf("lifted offer %d held until %d seconds after the lift, then %d", lifted, nowUnix()-seen, price)
	if price != buyPrice(high) || high > yesSpot(market)+1 || price >= lifted {
		t.Fatalf("offer %d after the lift left the window, YES high %d, spot %d", price, high, yesSpot(market))
	}
}

// A side sells only while the least reserve of either side over the window
// covers all the shares it offers, one share of depth per share (VAULT-SPEC
// D7). On a pool of 200,000 shares per side, a YES side of 200,001 shares
// offers its 200,000 for sale; one share more takes the whole offer away, and
// the quotes and the breakdown report no vault depth while buys go to the AMM.
// The provider of that share can still withdraw it, and the offer is back.
func TestTheVaultSellsOnlyWhileThePoolCoversTheWholeSide(cur realm, t *testing.T) {
	resetRealm()
	market := pricedMarket(cur, t, "Depth boundary")
	_, _, depth, _ := windowOf(market)
	eqUint(t, "pool depth", depth, pricedSeed)
	depositSide(cur, bob(), market, true, pricedSeed+1)
	check := func(label string, offered int64) {
		t.Helper()
		_, got := vaultOffer(market, true)
		eqUint(t, label+": offer", got, offered)
		eqUint(t, label+": breakdown depth", GetLiquidityBreakdown(market, true).VaultDepth, offered)
		quote := QuoteBootstrapBuy(market, true, math.I64(10_000))
		if (offered == 0) != quote.VaultShares.IsZero() {
			t.Fatalf("%s: the quote takes %s from the vault", label, quote.VaultShares.String())
		}
	}
	check("a side the pool covers", pricedSeed)
	depositSide(cur, carol(), market, true, 1)
	check("one share more than the pool covers", 0)
	if source := QuoteBootstrapBuy(market, true, math.I64(10_000)).Source; source != "amm" {
		t.Fatalf("a buy would go to %s", source)
	}
	exitSide(cur, market, carol(), true)
	check("after the withdrawal of that share", pricedSeed)
	if _, _, source := vaultBuy(cur, market, erin(), true, 10_000); source != "otc" {
		t.Fatalf("the buy went to %s", source)
	}
}

// Pool liquidity that leaves takes the vault's offer away at once, and
// liquidity that comes back does not restore it while the window holds the
// low depth (VAULT-SPEC D7). The seed provider removes 60% of the pool, which
// no longer covers the YES side's 499,999 shares for sale, and adds the
// liquidity back in the next block. The provider of the side can still
// withdraw, and a side that offers no more than the low depth sells again at
// once. Once the low has left the window, the pool covers the whole side again.
func TestRemovingPoolLiquidityStopsVaultSalesAtOnce(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Depth after a removal", 1_000_000)
	m := pamm.GetMarket(market)
	poolId := poolOf(market)
	depositSide(cur, bob(), market, true, 500_000)
	if _, offered := vaultOffer(market, true); !offered.Eq(math.I64(499_999)) {
		t.Fatalf("offer %s before the removal", offered.String())
	}
	lp := shares.BalanceOf(alice(), amm.LpId(poolId))
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.RemoveLiquidity(cross(cur), alice(), poolId, math.ToInt64(math.MulDiv(lp, math.I64(6), math.I64(10))), 0, 0, alice())
	_, _, low, ready := windowOf(market)
	if !ready || !low.Lt(math.I64(499_999)) {
		t.Fatalf("depth %s after the removal", low.String())
	}
	if _, offered := vaultOffer(market, true); !offered.IsZero() {
		t.Fatalf("offer %s after the removal", offered.String())
	}

	testing.SkipHeights(1)
	seen := nowUnix()
	back := math.Min(shares.BalanceOf(alice(), m.Id), shares.BalanceOf(alice(), m.NoId))
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.AddLiquidity(cross(cur), alice(), m.Id, m.NoId, FeeIdOf(market), math.ToInt64(back), math.ToInt64(back), 0, 0, alice())
	if _, _, depth, _ := windowOf(market); !depth.Eq(low) {
		t.Fatalf("depth %s after the liquidity came back, %s before", depth.String(), low.String())
	}
	if _, offered := vaultOffer(market, true); !offered.IsZero() {
		t.Fatalf("offer %s after the liquidity came back", offered.String())
	}
	// Bob withdraws 200,000 shares: the side's 299,999 shares for sale are
	// covered by the low depth.
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	out, _ := WithdrawFromVault(cross(cur), market, true, 200_000, bob())
	eqUint(t, "Bob's withdrawal", out, 200_000)
	if _, offered := vaultOffer(market, true); !offered.Eq(math.I64(299_999)) {
		t.Fatalf("offer %s after the withdrawal", offered.String())
	}
	skipTo(windowExpiry(seen))
	if _, _, depth, _ := windowOf(market); !depth.Gt(math.I64(990_000)) {
		t.Fatalf("depth %s once the low left the window", depth.String())
	}
}

// Quotes, the breakdown and the fill agree (VAULT-SPEC D7, section 6). After
// Dave lifts YES, each side is quoted and then bought on the same pool state,
// for one unit of collateral, for amounts whose invoices round, and for more
// than the side offers, where the vault sells all it offers and the AMM takes
// the rest. QuoteBuy and QuoteBootstrapBuy report the shares and the
// collateral of the vault leg, the total and the venues of the buy, and the
// breakdown reports the price the vault charges. A minimum output one share
// above the quote aborts the buy.
func TestQuotesAndTheBreakdownMatchTheFill(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Quotes match the fill", 1_000_000)
	depositSide(cur, bob(), market, true, 150_000)
	depositSide(cur, carol(), market, false, 150_000)
	splitFor(cur, dave(), market, 400_000)
	swapChunks(cur, dave(), market, false, math.I64(300_000))
	testing.SkipHeights(1)
	for _, isYes := range []bool{true, false} {
		id := sideOf(market, isYes)
		for _, c := range []int64{1, 3, 7_777, 20_001, 150_000} {
			side := getVault(market).side(isYes)
			total, earned := side.total.Clone(), side.collateral.Clone()
			quoted, quotedVault := QuoteBuy(market, isYes, math.I64(c))
			full := QuoteBootstrapBuy(market, isYes, math.I64(c))
			b := GetLiquidityBreakdown(market, isYes)
			if b.EffectiveBps == 0 {
				t.Fatalf("YES side %v: the vault offers nothing", isYes)
			}
			before := shares.BalanceOf(erin(), id)
			pay(cur, erin(), c)
			got, source := Buy(cross(cur), market, isYes, c, math.ToInt64(full.Shares), erin())
			testing.SetOriginSend(chain.NewCoins())
			fromVault, paid := math.Sub(total, side.total), math.Sub(side.collateral, earned)
			t.Logf("YES side %v, %d: %s from the vault for %s at %d, %s in all (%s)", isYes, c,
				fromVault.String(), paid.String(), b.EffectiveBps, got.String(), source)
			if !quotedVault.Eq(fromVault) || !full.VaultShares.Eq(fromVault) || !full.VaultUsed.Eq(paid) ||
				!full.Shares.Eq(got) || !quoted.Eq(got) || full.Source != source ||
				!math.Sub(shares.BalanceOf(erin(), id), before).Eq(got) {
				t.Fatalf("YES side %v, %d: quoted %s (%s from the vault for %s, %s), bought %s (%s from the vault for %s, %s)",
					isYes, c, full.Shares.String(), full.VaultShares.String(), full.VaultUsed.String(), full.Source,
					got.String(), fromVault.String(), paid.String(), source)
			}
			if !paid.Eq(invoiceFor(fromVault, b.EffectiveBps)) || paid.Gt(math.I64(c)) || fromVault.IsZero() {
				t.Fatalf("YES side %v, %d: %s shares for %s at %d", isYes, c, fromVault.String(), paid.String(),
					b.EffectiveBps)
			}
		}
	}
	// A buy whose minimum output is one share above its quote aborts. A test
	// keeps what an aborted call did before it failed, which a chain reverts,
	// so this runs last.
	depositSide(cur, bob(), market, true, 50_000)
	quote := QuoteBootstrapBuy(market, true, math.I64(10_000))
	pay(cur, erin(), 10_000)
	mustAbortWith(t, "a minimum one share above the quote", "insufficient output", func() {
		Buy(cross(cur), market, true, 10_000, math.ToInt64(quote.Shares)+1, erin())
	})
	testing.SetOriginSend(chain.NewCoins())
}

// The offer is capped at par (VAULT-SPEC D7): with YES lifted to about 9800,
// the YES high plus half the spread is above 10,000, so the vault sells YES at
// exactly 10,000, one share per unit of collateral.
func TestTheOfferIsCappedAtPar(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Offer at par", 1_000_000)
	depositSide(cur, bob(), market, true, 100_000)
	splitFor(cur, dave(), market, 10_000_000)
	liftYes(cur, dave(), market, 9800)
	testing.SkipHeights(1)
	high, _, depth, _ := windowOf(market)
	if high < 9800 || high+spreadFor(high)/2 <= math.BPS || depth.Lt(math.I64(99_999)) {
		t.Fatalf("YES high %d, depth %s", high, depth.String())
	}
	if b := GetLiquidityBreakdown(market, true); b.EffectiveBps != math.BPS || !b.VaultDepth.Eq(math.I64(99_999)) {
		t.Fatalf("the breakdown reports %s at %d", b.VaultDepth.String(), b.EffectiveBps)
	}
	sold, earned, source := vaultBuy(cur, market, erin(), true, 12_345)
	if source != "otc" || !sold.Eq(math.I64(12_345)) || !earned.Eq(math.I64(12_345)) {
		t.Fatalf("the vault sold %s YES for %s (%s)", sold.String(), earned.String(), source)
	}
}

// The vault sells only while the market trades (VAULT-SPEC D7): once the
// resolver closes the market, the offer of each side, the quotes and the
// depth and price in the breakdown are zero, though the pool's window is still
// ready and the side still holds its inventory; after resolution and
// finalization as well. A buy is refused after the close.
func TestTheVaultOffersNothingOnceTheMarketCloses(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	market := bootstrapClosable(cur, t, "Offer at the close", 1_000_000)
	warmUp()
	useTestTreasury()
	depositSide(cur, bob(), market, true, 100_000)
	depositSide(cur, carol(), market, false, 100_000)
	if _, offered := vaultOffer(market, true); !offered.Eq(math.I64(99_999)) {
		t.Fatalf("offer %s before the close", offered.String())
	}
	check := func(label string) {
		t.Helper()
		for _, isYes := range []bool{true, false} {
			if price, offered := vaultOffer(market, isYes); price != 0 || !offered.IsZero() {
				t.Fatalf("%s: the vault offers %s at %d", label, offered.String(), price)
			}
			quoted, fromVault := QuoteBuy(market, isYes, math.I64(10_000))
			full := QuoteBootstrapBuy(market, isYes, math.I64(10_000))
			if !fromVault.IsZero() || !full.VaultShares.IsZero() || !full.VaultUsed.IsZero() || full.UsesVault ||
				!quoted.IsZero() || !full.Shares.IsZero() {
				t.Fatalf("%s: the quotes report %s shares, %s from the vault", label, full.Shares.String(),
					full.VaultShares.String())
			}
			if b := GetLiquidityBreakdown(market, isYes); !b.VaultDepth.IsZero() || b.EffectiveBps != 0 {
				t.Fatalf("%s: the breakdown reports %s at %d", label, b.VaultDepth.String(), b.EffectiveBps)
			}
		}
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	check("after the close")
	if _, _, _, ready := windowOf(market); !ready {
		t.Fatal("the pool's window is no longer ready, so the test shows nothing")
	}
	pay(cur, erin(), 10_000)
	mustAbortWith(t, "a buy after the close", "market closed", func() {
		Buy(cross(cur), market, true, 10_000, 0, erin())
	})
	testing.SetOriginSend(chain.NewCoins())
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, true)
	FinalizeMarket(cross(cur), market)
	check("after finalization")
}
