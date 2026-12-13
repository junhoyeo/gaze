package router

import (
	"chain"
	"strconv"
	"testing"

	poolmath "gno.land/p/gauge/amm"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// Tests of the vault's price source (VAULT-SPEC D7, section 7 items 20 to 23).
// p is the average of the pool's YES probability accumulator over a window of
// MinTwapInterval to 2 * MinTwapInterval seconds that starts at a checkpoint.
// A swap adds to the accumulator only for the seconds it lasts, so a swap that
// is undone in the transaction that reads p moves nothing.

func mallory() address {
	return address("g1mallory00000000000000000000000000000000")
}

// swapPool sells amount of one side of a market's pool for the other side, from
// who's own shares, as a user can in a MsgRun through amm.SwapExactIn.
var swapPool = func(cur realm, who address, market string, sellYes bool, amount *uint256.Uint) *uint256.Uint {
	testing.SetRealm(testing.NewUserRealm(who))
	poolId, yesIs0 := poolFor(market)
	return amm.SwapExactIn(cross(cur), who, poolId, amount, uint256.Zero(), sellYes == yesIs0, who)
}

// swapChunks sells total in eight swaps, each below the pool's price impact
// ceiling, and returns what the pool paid.
var swapChunks = func(cur realm, who address, market string, sellYes bool, total *uint256.Uint) *uint256.Uint {
	got := zero()
	left := total.Clone()
	for i := 0; i < 8; i++ {
		amount := math.Div(total, math.I64(8))
		if i == 7 {
			amount = left
		}
		got = math.Add(got, swapPool(cur, who, market, sellYes, amount))
		left = math.Sub(left, amount)
	}
	return got
}

// yesSpot returns the YES price of a market's pool at its current reserves.
func yesSpot(market string) int64 {
	poolId, yesIs0 := poolFor(market)
	return yesSpotPrice(poolId, yesIs0)
}

// yesCumulative returns the YES accumulator of a market's pool at the block
// time, as the AMM computes it.
func yesCumulative(market string) *uint256.Uint {
	poolId, _ := poolFor(market)
	return amm.CumulativeAt(poolId, nowUnix())
}

// yesRate returns what the YES accumulator of a market's pool adds per second
// at its current reserves: the YES probability, the NO reserve over both
// reserves, with 10^18 precision.
func yesRate(market string) *uint256.Uint {
	poolId, yesIs0 := poolFor(market)
	yes, no := amm.Reserves(poolId)
	if !yesIs0 {
		yes, no = no, yes
	}
	return math.MulDiv(no, math.I64(poolmath.ProbabilityScale), math.Add(yes, no))
}

// priceTwins bootstraps two markets in one block with the same pool, deposits
// and budget, warms both up and returns their bootstrap time. Each test trades
// on the second market and compares it with the first. Both pools were seeded
// at the bootstrap checkpoint, where their accumulators read zero.
var priceTwins = func(cur realm, t *testing.T, desc string, yesDeposit, noDeposit int64) (string, string, int64) {
	t.Helper()
	start := nowUnix()
	markets := []string{}
	for _, name := range []string{" honest", " attacked"} {
		market := bootstrapClosable(cur, t, desc+name, 1_000_000)
		if !yesCumulative(market).IsZero() {
			t.Fatal("a freshly seeded pool has an accumulator")
		}
		depositSide(cur, bob(), market, true, yesDeposit)
		depositSide(cur, carol(), market, false, noDeposit)
		testing.SetRealm(testing.NewUserRealm(alice()))
		fundRouter(100_000)
		FundBudget(cross(cur), market, 100_000)
		testing.SetOriginSend(chain.NewCoins())
		markets = append(markets, market)
	}
	warmUp()
	return markets[0], markets[1], start
}

// Item 20: a caller who swaps the pool far from its price, calls a vault fill,
// RebalanceBootstrapVault or a settlement in the same transaction, and swaps
// back gets the result of the same call without the swaps. A swap that lasts
// one block moves p only by what the accumulator records for its five seconds.
func TestASwapUndoneInTheSameTransactionMovesNoPrice(cur realm, t *testing.T) {
	resetRealm()
	honest, attacked, start := priceTwins(cur, t, "Undone swap", 300_000, 300_000)
	splitFor(cur, mallory(), attacked, 1_200_000)
	if p := TwapPriceBps(honest); p != 5000 || TwapPriceBps(attacked) != p {
		t.Fatalf("twin prices %d and %d", p, TwapPriceBps(attacked))
	}

	// A YES fill after a swap that depresses YES. 50,500 buys exactly 100,000
	// YES at 5000 plus the spread, so no remainder goes to the AMM or the mint.
	noGot := swapChunks(cur, mallory(), attacked, true, math.I64(400_000))
	if spot := yesSpot(attacked); spot > 4000 {
		t.Fatalf("the swap left YES at %d", spot)
	}
	pay(cur, mallory(), 50_500)
	outA, sourceA := Buy(cross(cur), attacked, true, 50_500, 0, mallory())
	testing.SetOriginSend(chain.NewCoins())
	swapChunks(cur, mallory(), attacked, false, noGot)
	pay(cur, mallory(), 50_500)
	outH, sourceH := Buy(cross(cur), honest, true, 50_500, 0, mallory())
	testing.SetOriginSend(chain.NewCoins())
	if sourceA != "otc" || sourceH != "otc" || !outA.Eq(outH) {
		t.Fatalf("fills: %s YES from %s, %s YES from %s", outA.String(), sourceA, outH.String(), sourceH)
	}
	eqUint(t, "YES filled", outA, 100_000)
	_, _, bobA := PositionOf(attacked, bob())
	_, _, bobH := PositionOf(honest, bob())
	if !bobA.Eq(bobH) {
		t.Fatalf("YES provider earned %s, %s without the swaps", bobA.String(), bobH.String())
	}

	// A rebalance after a swap that lifts YES.
	yesGot := swapChunks(cur, mallory(), attacked, false, math.I64(400_000))
	if spot := yesSpot(attacked); spot < 6000 {
		t.Fatalf("the swap left YES at %d", spot)
	}
	testing.SetRealm(testing.NewUserRealm(mallory()))
	mergedA, yesA := RebalanceBootstrapVault(cross(cur), attacked, zero(), 0)
	swapChunks(cur, mallory(), attacked, true, yesGot)
	mergedH, yesH := RebalanceBootstrapVault(cross(cur), honest, zero(), 0)
	if !mergedA.Eq(mergedH) || !yesA.Eq(yesH) {
		t.Fatalf("rebalance: %s pairs, YES %s; without the swaps %s pairs, YES %s",
			mergedA.String(), yesA.String(), mergedH.String(), yesH.String())
	}
	eqUint(t, "pairs merged", mergedA, 199_999)
	eqUint(t, "YES side's part", yesA, 99_999)

	// A swap that lifts YES and lasts one block. The accumulator adds the lifted
	// rate for five seconds, and p is the average over the window from the
	// bootstrap checkpoint.
	swapChunks(cur, mallory(), attacked, false, math.I64(400_000))
	lifted := yesSpot(attacked)
	extra := math.Mul(math.Sub(yesRate(attacked), yesRate(honest)), math.I64(5))
	testing.SkipHeights(1)
	if !math.Sub(yesCumulative(attacked), yesCumulative(honest)).Eq(extra) {
		t.Fatal("the accumulators differ by more than the lifted rate for five seconds")
	}
	want := ClampPrice(poolmath.TwapBetween(uint256.Zero(), yesCumulative(attacked), start, nowUnix()))
	pA, pH := TwapPriceBps(attacked), TwapPriceBps(honest)
	t.Logf("one block at YES %d moves p from %d to %d", lifted, pH, pA)
	if pH != 5000 || pA != want || pA <= pH || pA-pH > 10 {
		t.Fatalf("p %d after a lift of one block, %d without, %d from the accumulator", pA, pH, want)
	}
}

// Item 20 at settlement: a swap in the block of the close lasts no time inside
// a window that ends at the close. The pool halts at the close, so the swap
// cannot be undone, and it does not need to be.
func TestASwapInTheCloseBlockMovesNoSettlementPrice(cur realm, t *testing.T) {
	resetRealm()
	honest, attacked, _ := priceTwins(cur, t, "Swap at the close", 300_000, 100_000)
	splitFor(cur, mallory(), attacked, 500_000)
	swapChunks(cur, mallory(), attacked, false, math.I64(400_000))
	if spot := yesSpot(attacked); spot < 6000 {
		t.Fatalf("the swap left YES at %d", spot)
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), attacked)
	pamm.CloseMarket(cross(cur), honest)
	distributedA, mergedA := SettleRebalanceBudget(cross(cur), attacked)
	distributedH, mergedH := SettleRebalanceBudget(cross(cur), honest)
	vA, vH := getVault(attacked), getVault(honest)
	if !distributedA.Eq(distributedH) || !mergedA.Eq(mergedH) ||
		!vA.yes.collateral.Eq(vH.yes.collateral) || !vA.no.collateral.Eq(vH.no.collateral) {
		t.Fatalf("settlement after the swap: YES %s, NO %s; without it: YES %s, NO %s",
			vA.yes.collateral.String(), vA.no.collateral.String(),
			vH.yes.collateral.String(), vH.no.collateral.String())
	}
	// At 5000 the YES side takes half of the 99,999 merged pairs and three
	// quarters of the budget, by its 300,000 shares against 100,000.
	eqUint(t, "pairs merged", mergedA, 99_999)
	eqUint(t, "YES side's collateral", vA.yes.collateral, 49_999+75_000)
	eqUint(t, "NO side's collateral", vA.no.collateral, 50_000+25_000)
}

// Item 21: in the first MinTwapInterval seconds after bootstrap the market has
// no price. Vault fills are refused, so buys go to the AMM and the mint path,
// mergeByMint is refused, and RebalanceBootstrapVault aborts. With a checkpoint
// MinTwapInterval old they work. After a longer gap they stop again until a new
// checkpoint is that old.
func TestNoPriceInTheFirstWindowAfterBootstrap(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "First window", 1_000_000)
	start := nowUnix()
	depositSide(cur, bob(), market, true, 100_000)
	depositSide(cur, carol(), market, false, 100_000)
	pay(cur, alice(), 100_000)
	FundBudget(cross(cur), market, 100_000)
	testing.SetOriginSend(chain.NewCoins())
	splitFor(cur, dave(), market, 10_000)

	refused := func(label string) {
		t.Helper()
		if p := TwapPriceBps(market); p != 0 {
			t.Fatalf("%s: price %d", label, p)
		}
		if quote := QuoteBootstrapBuy(market, true, math.I64(10_000)); !quote.VaultShares.IsZero() {
			t.Fatalf("%s: the vault quoted %s YES", label, quote.VaultShares.String())
		}
		testing.SetRealm(testing.NewUserRealm(mallory()))
		mustAbortWith(t, label+": rebalance", "no price", func() {
			RebalanceBootstrapVault(cross(cur), market, uint256.Zero(), 0)
		})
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
	// A one-share sale merges against the vault, which needs the price.
	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbortWith(t, "mergeByMint at bootstrap", "no price", func() {
		Sell(cross(cur), market, true, math.I64(1), uint256.Zero(), dave())
	})

	testing.SkipHeights(MinTwapInterval/5 - 1)
	refused("one block before the window")

	testing.SkipHeights(1)
	if nowUnix()-start != MinTwapInterval || TwapPriceBps(market) == 0 {
		t.Fatalf("no price %d seconds after bootstrap", nowUnix()-start)
	}
	testing.SetRealm(testing.NewUserRealm(dave()))
	if _, source := Sell(cross(cur), market, true, math.I64(1), uint256.Zero(), dave()); source != "mint" {
		t.Fatalf("a one-share sale went to %s", source)
	}
	pay(cur, alice(), 10_000)
	if _, source := Buy(cross(cur), market, true, 10_000, 0, alice()); source != "otc" && source != "mult" {
		t.Fatalf("a small buy after the window went to %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	testing.SetRealm(testing.NewUserRealm(mallory()))
	if merged, _ := RebalanceBootstrapVault(cross(cur), market, uint256.Zero(), 0); merged.IsZero() {
		t.Fatal("the rebalance merged nothing")
	}

	// The checkpoint the calls above recorded is the newest. More than
	// 2 * MinTwapInterval later no window qualifies.
	testing.SkipHeights(2*MinTwapInterval/5 + 1)
	refused("after a gap without checkpoints")
	UpdateTwap(cross(cur), market)
	testing.SkipHeights(MinTwapInterval/5 - 1)
	refused("one block before the new window")
	testing.SkipHeights(1)
	if quote := QuoteBootstrapBuy(market, true, math.I64(10_000)); quote.VaultShares.IsZero() {
		t.Fatal("the vault sells nothing MinTwapInterval after the new checkpoint")
	}
}

// Item 22: settlement prices the market over the window that ends at the
// close. Checkpoint attempts, liquidity moves and time after the close leave p
// as it was at the close, and swaps are halted.
func TestSettlementWindowEndsAtTheClose(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Window ends at the close", 1_000_000)
	depositSide(cur, bob(), market, true, 300_000)
	depositSide(cur, carol(), market, false, 100_000)
	pay(cur, alice(), 100_000)
	FundBudget(cross(cur), market, 100_000)
	testing.SetOriginSend(chain.NewCoins())

	// Half a window after bootstrap a buy lifts YES, and the resolver closes
	// the market half a window later. The window from the bootstrap checkpoint
	// to the close holds even odds and the lifted price for equal times.
	testing.SkipHeights(MinTwapInterval / 10)
	pay(cur, dave(), 100_000)
	if _, source := Buy(cross(cur), market, true, 100_000, 0, dave()); source != "amm" {
		t.Fatalf("source: %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(MinTwapInterval / 10)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	p, spot := TwapPriceBps(market), yesSpot(market)
	if p <= 5000 || p >= spot {
		t.Fatalf("price %d at the close, spot %d", p, spot)
	}

	// After the close: a checkpoint attempt, liquidity that leaves and comes
	// back in amounts that round, time, and a swap that the pool halts.
	UpdateTwap(cross(cur), market)
	rate := yesRate(market)
	m := pamm.GetMarket(market)
	poolId, _ := poolFor(market)
	lp := shares.BalanceOf(alice(), amm.LpId(poolId))
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.RemoveLiquidity(cross(cur), alice(), poolId, math.Div(lp, math.I64(3)), zero(), zero(), alice())
	testing.SkipHeights(1_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.AddLiquidity(cross(cur), alice(), m.Id, m.NoId, FeeIdOf(market), math.I64(12_345), math.I64(12_345),
		zero(), zero(), alice())
	if yesRate(market).Eq(rate) {
		t.Fatal("the liquidity moves kept the reserve ratio, so the test shows nothing")
	}
	mustAbort(t, "swap after the close", func() {
		swapPool(cur, dave(), market, true, math.I64(1_000))
	})
	testing.SkipHeights(1_000)
	UpdateTwap(cross(cur), market)
	if got := TwapPriceBps(market); got != p {
		t.Fatalf("price %d after the close, %d at the close", got, p)
	}

	v := getVault(market)
	distributed, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "pairs merged", merged, 99_999)
	eqUint(t, "distributed", distributed, 199_999)
	yesBudget := 100_000 * 300_000 * p / (300_000*p + 100_000*(math.BPS-p))
	eqUint(t, "YES side's collateral", v.yes.collateral, 99_999*p/math.BPS+yesBudget)
}

// Item 22: with no checkpoint between 2 * MinTwapInterval and MinTwapInterval
// before the close, settlement skips its merge and splits the budget at 5000,
// whatever the pool's price. One market closes half a window after bootstrap,
// the other three windows after it with no call in between.
func TestSettlementWithoutAWindowSplitsTheBudgetEvenly(cur realm, t *testing.T) {
	resetRealm()
	for _, wait := range []int64{MinTwapInterval / 2, 3 * MinTwapInterval} {
		market := bootstrapClosable(cur, t, "No window at the close "+strconv.FormatInt(wait, 10), 1_000_000)
		depositSide(cur, bob(), market, true, 300_000)
		depositSide(cur, carol(), market, false, 100_000)
		pay(cur, alice(), 100_000)
		FundBudget(cross(cur), market, 100_000)
		pay(cur, dave(), 200_000)
		Buy(cross(cur), market, true, 200_000, 0, dave())
		testing.SetOriginSend(chain.NewCoins())
		testing.SkipHeights(wait / 5)
		testing.SetRealm(testing.NewUserRealm(alice()))
		pamm.CloseMarket(cross(cur), market)
		if p := TwapPriceBps(market); p != 0 || yesSpot(market) <= 5500 {
			t.Fatalf("closed after %d seconds: price %d, spot %d", wait, p, yesSpot(market))
		}
		v := getVault(market)
		distributed, merged := SettleRebalanceBudget(cross(cur), market)
		eqUint(t, "pairs merged", merged, 0)
		eqUint(t, "distributed", distributed, 100_000)
		// 300,000 YES shares against 100,000 NO shares at even odds.
		eqUint(t, "YES side's budget", v.yes.collateral, 75_000)
		eqUint(t, "NO side's budget", v.no.collateral, 25_000)
	}
}

// Item 23: a checkpoint stores the accumulator, never a price. Two pools take
// the same swaps in one block, a lift and its undo. A checkpoint recorded while
// one pool is lifted and a checkpoint recorded after the other is restored give
// the same prices for the next hour. A lift that lasts a block shows in later
// prices exactly as the accumulator recorded its five seconds.
func TestACheckpointRecordedAfterASwapStoresNoPrice(cur realm, t *testing.T) {
	resetRealm()
	honest, attacked, _ := priceTwins(cur, t, "Checkpoint after a swap", 300_000, 300_000)
	for _, market := range []string{attacked, honest} {
		splitFor(cur, mallory(), market, 500_000)
		yesGot := swapChunks(cur, mallory(), market, false, math.I64(400_000))
		if market == attacked {
			if spot := yesSpot(market); spot < 6000 {
				t.Fatalf("the swap left YES at %d", spot)
			}
			testing.SetRealm(testing.NewUserRealm(mallory()))
			UpdateTwap(cross(cur), market)
		}
		swapChunks(cur, mallory(), market, true, yesGot)
		if market == honest {
			testing.SetRealm(testing.NewUserRealm(mallory()))
			UpdateTwap(cross(cur), market)
		}
	}
	if !yesRate(attacked).Eq(yesRate(honest)) {
		t.Fatal("the two pools ended the block at different prices")
	}
	for i := int64(1); i <= 6; i++ {
		testing.SkipHeights(MinTwapInterval / 30)
		if pA, pH := TwapPriceBps(attacked), TwapPriceBps(honest); pA != pH || pA == 0 {
			t.Fatalf("%d seconds after the checkpoints: price %d, %d without the lift", i*MinTwapInterval/6, pA, pH)
		}
	}

	// A lift that lasts one block after the checkpoint. The next window that
	// starts at this checkpoint holds the five lifted seconds.
	splitFor(cur, mallory(), attacked, 500_000)
	yesGot := swapChunks(cur, mallory(), attacked, false, math.I64(400_000))
	testing.SetRealm(testing.NewUserRealm(mallory()))
	UpdateTwap(cross(cur), attacked)
	checkpointAt, checkpointValue := nowUnix(), yesCumulative(attacked)
	testing.SkipHeights(1)
	swapChunks(cur, mallory(), attacked, true, yesGot)
	testing.SkipHeights(MinTwapInterval/5 - 1)
	want := ClampPrice(poolmath.TwapBetween(checkpointValue, yesCumulative(attacked), checkpointAt, nowUnix()))
	if got := TwapPriceBps(attacked); got != want {
		t.Fatalf("price %d, the accumulator gives %d", got, want)
	}
}
