package router

import (
	"chain"
	"strconv"
	"testing"
	"time"

	poolmath "gno.land/p/gauge/amm"
	"gno.land/p/gauge/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// Tests of the vault's price source (VAULT-SPEC D7, section 7 items 20 to 28).
// p is the average of the pool's YES probability accumulator over a window of
// MinTwapInterval to 2 * MinTwapInterval seconds that starts at a checkpoint.
// A swap adds to the accumulator only for the seconds it lasts, so a swap that
// is undone in the transaction that reads p moves nothing.

func mallory() address {
	return testutils.TestAddress("mallory")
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

// liftYes sells NO from who's shares into a market's pool until the YES spot
// price reaches target, in swaps that stay under the pool's price impact
// ceiling of 1200, as a MsgRun can, and returns the NO sold and the YES the
// pool paid. It is the lift of the bounded price review's reproductions: each
// swap grows the NO reserve by a fraction that moves the price about 100 basis
// points, at most 40% of the reserve, halved until its impact is at most 1150.
var liftYes = func(cur realm, who address, market string, target int64) (*uint256.Uint, *uint256.Uint) {
	poolId, yesIs0 := poolFor(market)
	noIn, yesOut := zero(), zero()
	for yesSpot(market) < target {
		r0, r1 := amm.Reserves(poolId)
		noReserve := r1
		if !yesIs0 {
			noReserve = r0
		}
		// The price moves by about 2 p (1 - p) times the reserve's growth, so
		// growing the reserve by 10^5 / (2 p (1 - p)) parts in 10^7 moves it
		// by about 100 basis points.
		p := yesSpot(market)
		growth := int64(1_000_000_000) / (2 * p * (math.BPS - p) / 10_000)
		if growth > 4_000_000 {
			growth = 4_000_000
		}
		amount := math.MulDiv(noReserve, math.I64(growth), math.I64(10_000_000))
		if amount.IsZero() {
			amount = math.I64(1)
		}
		for amm.PriceImpactOf(poolId, amount, !yesIs0, nowUnix()) > 1150 {
			amount = math.Div(amount, math.I64(2))
		}
		yesOut = math.Add(yesOut, swapPool(cur, who, market, false, amount))
		noIn = math.Add(noIn, amount)
	}
	return noIn, yesOut
}

// oneBlockShare is the most that a price held for one block can move the
// average over a window of the given seconds: five seconds' share of 10000
// basis points, rounded up.
func oneBlockShare(window int64) int64 {
	return (5*math.BPS + window - 1) / window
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
	return amm.CumulativeAt(poolId)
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

// Item 22: settlement prices the market over the window that ends at the
// close, however long after the close it runs. Twin markets take the same lift
// of YES and close in the same block. One settles in that block; the other
// settles three windows later, when no checkpoint lies within 2 *
// MinTwapInterval of the block time, so a window that ended at the block time
// would leave it without a price. Both merge the same pairs and split the
// budget alike.
func TestALateSettlementUsesTheWindowAtTheClose(cur realm, t *testing.T) {
	resetRealm()
	early, late, _ := priceTwins(cur, t, "Late settlement", 300_000, 100_000)
	for _, market := range []string{early, late} {
		splitFor(cur, mallory(), market, 500_000)
		swapChunks(cur, mallory(), market, false, math.I64(400_000))
	}
	if spot := yesSpot(late); spot < 6000 {
		t.Fatalf("the swap left YES at %d", spot)
	}
	testing.SkipHeights(MinTwapInterval / 10)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), early)
	pamm.CloseMarket(cross(cur), late)
	p := TwapPriceBps(early)
	distributedE, mergedE := SettleRebalanceBudget(cross(cur), early)

	testing.SkipHeights(3 * MinTwapInterval / 5)
	testing.SetRealm(testing.NewUserRealm(alice()))
	distributedL, mergedL := SettleRebalanceBudget(cross(cur), late)
	vE, vL := getVault(early), getVault(late)
	if p <= 5000 || mergedE.IsZero() {
		t.Fatalf("price %d and %s pairs merged at the close, so the test shows nothing", p, mergedE.String())
	}
	if !distributedL.Eq(distributedE) || !mergedL.Eq(mergedE) ||
		!vL.yes.collateral.Eq(vE.yes.collateral) || !vL.no.collateral.Eq(vE.no.collateral) {
		t.Fatalf("settled late: %s pairs, YES %s, NO %s; at the close: %s pairs, YES %s, NO %s",
			mergedL.String(), vL.yes.collateral.String(), vL.no.collateral.String(),
			mergedE.String(), vE.yes.collateral.String(), vE.no.collateral.String())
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

// Item 24: the pool accumulates the YES probability, which lies in [0, 1], so a
// swap held for one block moves p by at most one block's share of the window,
// 10000 * 5 / 1800 basis points rounded up, however far it moves the pool.
// Lifts of a 1,000,000 pool to YES 7060, 9908 and 9999 sell 552,658, 9.6
// million and 110.8 million NO into it, and each lasts the block before the
// first window qualifies. They move p by 5, 13 and 13. The reserve ratio that
// the pool accumulated before has no bound: the same lifts moved p to 5009,
// 5650 and 9709.
func TestASwapHeldForOneBlockMovesPByAtMostItsShareOfTheWindow(cur realm, t *testing.T) {
	bound := oneBlockShare(MinTwapInterval)
	for _, target := range []int64{7000, 9900, 9999} {
		resetRealm()
		suffix := strconv.FormatInt(target, 10)
		honest := bootstrap(cur, t, "One block honest "+suffix, 1_000_000)
		attacked := bootstrap(cur, t, "One block attacked "+suffix, 1_000_000)
		testing.SkipHeights(MinTwapInterval/5 - 1)
		splitFor(cur, mallory(), attacked, 400_000_000)
		sold, _ := liftYes(cur, mallory(), attacked, target)
		lifted := yesSpot(attacked)
		extra := math.Mul(math.Sub(yesRate(attacked), yesRate(honest)), math.I64(5))
		testing.SkipHeights(1)
		if !math.Sub(yesCumulative(attacked), yesCumulative(honest)).Eq(extra) {
			t.Fatal("the accumulators differ by more than the lifted rate for five seconds")
		}
		pA, pH := TwapPriceBps(attacked), TwapPriceBps(honest)
		t.Logf("%s NO lift YES to %d for one block: p %d, %d without", sold.String(), lifted, pA, pH)
		if lifted < target || pH != 5000 || pA <= pH || pA-pH > bound {
			t.Fatalf("p %d after one block at YES %d, %d without; the bound is %d", pA, lifted, pH, bound)
		}
	}
}

// Item 25: the window lags a real move of the pool, so a vault fill sells a side
// at the higher of its window price p and its block-open probability, plus the
// spread. Five seconds after a trader lifts YES and keeps it, a YES fill pays the
// spot price, which is the block-open price until the block's first trade, and
// the YES provider earns it. A caller who then pushes the spot below p in the
// same block pays at least p: it pays the block-open price. mergeByMint pays the
// provider the same price as a fill. A sale reaches mergeByMint only when the
// pool's merge solver swaps nothing for it, which here is a single share whose
// cost rounds to zero, so the test calls mergeByMint as sellHeld does, with
// 50,000 shares.
func TestVaultFillsSellAtTheHigherOfTheWindowAndTheBlockOpenPrice(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Fill at the spot", 1_000_000)
	depositSide(cur, bob(), market, true, 300_000)
	pay(cur, alice(), 100_000)
	FundBudget(cross(cur), market, 100_000)
	testing.SetOriginSend(chain.NewCoins())
	warmUp()
	v := getVault(market)

	// The real move: Dave sells 400,000 NO into the pool and keeps the YES.
	splitFor(cur, dave(), market, 400_000)
	swapChunks(cur, dave(), market, false, math.I64(400_000))
	testing.SkipHeights(1)
	p, spot := TwapPriceBps(market), yesSpot(market)
	t.Logf("five seconds after the move: p %d, spot %d", p, spot)
	if p > 5010 || spot < 6500 {
		t.Fatalf("five seconds after the move: p %d, spot %d", p, spot)
	}
	price := buyPrice(spot)
	yesD, earned := v.yes.total.Clone(), v.yes.collateral.Clone()
	pay(cur, mallory(), 20_000)
	Buy(cross(cur), market, true, 20_000, 0, mallory())
	testing.SetOriginSend(chain.NewCoins())
	fill := sharesForCollateral(math.I64(20_000), price)
	eqUint(t, "YES sold after the move", math.Sub(yesD, v.yes.total), math.ToInt64(fill))
	eqUint(t, "YES provider's collateral", math.Sub(v.yes.collateral, earned),
		math.ToInt64(collateralForShares(fill, price)))

	// Mallory sells YES into the pool until its spot is below p, buys from the
	// vault and buys the YES back, all in the same block. She pays the block-open
	// price plus the spread, not p and not the spot.
	splitFor(cur, mallory(), market, 600_000)
	noGot := swapChunks(cur, mallory(), market, true, math.I64(600_000))
	if low := yesSpot(market); low >= p {
		t.Fatalf("the dump left YES at %d, p %d", low, p)
	}
	yesD, earned = v.yes.total.Clone(), v.yes.collateral.Clone()
	pay(cur, mallory(), 20_000)
	Buy(cross(cur), market, true, 20_000, 0, mallory())
	testing.SetOriginSend(chain.NewCoins())
	eqUint(t, "YES sold below p", math.Sub(yesD, v.yes.total), math.ToInt64(fill))
	eqUint(t, "YES provider's collateral below p", math.Sub(v.yes.collateral, earned),
		math.ToInt64(collateralForShares(fill, price)))
	swapChunks(cur, mallory(), market, false, noGot)

	// Erin's 50,000 NO merge with 50,000 YES from the vault, and the budget pays
	// the YES provider the block-open price plus the spread, though the round
	// trip left the spot below it.
	if back := yesSpot(market); back >= spot || back <= p {
		t.Fatalf("the swap back left YES at %d, block-open %d, p %d", back, spot, p)
	}
	splitFor(cur, erin(), market, 50_000)
	yesD, earned, budget := v.yes.total.Clone(), v.yes.collateral.Clone(), v.Budget.Clone()
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/gauge/router"))
	pullShares(cur, erin(), market, false, math.I64(50_000))
	mergeByMint(cur, market, false, math.I64(50_000), erin())
	cost := math.ToInt64(collateralForShares(math.I64(50_000), price))
	eqUint(t, "YES the merge took", math.Sub(yesD, v.yes.total), 50_000)
	eqUint(t, "YES provider's collateral from the merge", math.Sub(v.yes.collateral, earned), cost)
	eqUint(t, "budget the merge spent", math.Sub(budget, v.Budget), cost)
}

// blockOpenBps returns the YES probability of a market's pool before the first
// update of the current block.
func blockOpenBps(market string) int64 {
	poolId, _ := poolFor(market)
	return amm.BlockOpenYesBps(poolId)
}

// sideBps returns the price of one side for a YES price.
func sideBps(yesBps int64, isYes bool) int64 {
	if isYes {
		return yesBps
	}
	return math.BPS - yesBps
}

// Item 26: a vault fill sells a side at the higher of its p and its block-open
// probability, the pool's probability before the first update of the block. For
// each side, Dave moves the pool so that the side rises to about 6600 and keeps
// it. In the next block Mallory sells the side into the pool until its spot is
// below p, buys from the vault and swaps back. The push does not change the
// block-open price, so she pays it plus the spread, and the side's provider
// earns it. Before the change she paid p plus the spread.
func TestAPushBackToPBuysAtTheBlockOpenPrice(cur realm, t *testing.T) {
	for _, isYes := range []bool{true, false} {
		resetRealm()
		market := bootstrap(cur, t, "Push back to p "+boolString(isYes), 1_000_000)
		depositSide(cur, bob(), market, isYes, 300_000)
		warmUp()
		side := getVault(market).side(isYes)
		splitFor(cur, dave(), market, 400_000)
		swapChunks(cur, dave(), market, !isYes, math.I64(400_000))
		testing.SkipHeights(1)
		p, open := sideBps(TwapPriceBps(market), isYes), sideBps(blockOpenBps(market), isYes)
		if spot := sideBps(yesSpot(market), isYes); open != spot || open < p+1_000 {
			t.Fatalf("five seconds after the move: p %d, block-open %d, spot %d", p, open, spot)
		}

		splitFor(cur, mallory(), market, 600_000)
		got := swapChunks(cur, mallory(), market, isYes, math.I64(600_000))
		low := sideBps(yesSpot(market), isYes)
		if low >= p || sideBps(blockOpenBps(market), isYes) != open {
			t.Fatalf("the push left the side at %d, p %d, block-open %d", low, p,
				sideBps(blockOpenBps(market), isYes))
		}
		price := buyPrice(open)
		total, earned := side.total.Clone(), side.collateral.Clone()
		pay(cur, mallory(), 20_000)
		Buy(cross(cur), market, isYes, 20_000, 0, mallory())
		testing.SetOriginSend(chain.NewCoins())
		swapChunks(cur, mallory(), market, !isYes, got)
		t.Logf("YES side %v: p %d, block-open %d, pushed to %d; the fill paid %d", isYes, p, open, low, price)
		fill := sharesForCollateral(math.I64(20_000), price)
		eqUint(t, "shares the vault sold", math.Sub(total, side.total), math.ToInt64(fill))
		eqUint(t, "provider's collateral", math.Sub(side.collateral, earned),
			math.ToInt64(collateralForShares(fill, price)))
	}
}

// Item 26: a depositor who raises the spot of its side within a block does not
// raise the fill price for the buyers after it in that block. Bob holds the
// vault's inventory of the side. In one block he sells the other side into the
// pool, which lifts his side from 5000 to about 6600, and Erin then buys the
// side from the vault at 5000 plus the spread, the price at which the block
// opened. Before the change she paid the lifted spot plus the spread.
func TestADepositorWhoRaisesTheSpotDoesNotRaiseTheFillPrice(cur realm, t *testing.T) {
	for _, isYes := range []bool{true, false} {
		resetRealm()
		market := bootstrap(cur, t, "Depositor lifts the spot "+boolString(isYes), 1_000_000)
		depositSide(cur, bob(), market, isYes, 300_000)
		warmUp()
		side := getVault(market).side(isYes)
		splitFor(cur, bob(), market, 400_000)
		swapChunks(cur, bob(), market, !isYes, math.I64(400_000))
		lifted := sideBps(yesSpot(market), isYes)
		if lifted < 6_500 || TwapPriceBps(market) != 5000 || blockOpenBps(market) != 5000 {
			t.Fatalf("lifted to %d, p %d, block-open %d", lifted, TwapPriceBps(market), blockOpenBps(market))
		}
		price := buyPrice(5000)
		total, earned := side.total.Clone(), side.collateral.Clone()
		pay(cur, erin(), 20_000)
		Buy(cross(cur), market, isYes, 20_000, 0, erin())
		testing.SetOriginSend(chain.NewCoins())
		fill := sharesForCollateral(math.I64(20_000), price)
		eqUint(t, "shares the vault sold", math.Sub(total, side.total), math.ToInt64(fill))
		eqUint(t, "provider's collateral", math.Sub(side.collateral, earned),
			math.ToInt64(collateralForShares(fill, price)))
	}
}

// Item 27: after a real move RebalanceBootstrapVault aborts until p is within
// RebalanceToleranceBps of the block-open YES probability, for a lift and for a
// drop of YES. A keeper records a checkpoint 100 seconds before Dave moves the
// pool by about 1600 basis points. Five seconds after the move and every
// quarter window after that the rebalance aborts, because the windows still
// start before the move. Once the keeper's checkpoint is MinTwapInterval old,
// 100 of the window's 1800 seconds precede the move, p lags by about 90, and the
// rebalance merges at p, not at the block-open price. Before the change it
// merged right after the move, at the lagging p.
func TestTheRebalanceWaitsUntilTheWindowCatchesUpWithAMove(cur realm, t *testing.T) {
	for _, liftYes := range []bool{true, false} {
		resetRealm()
		market := bootstrap(cur, t, "Rebalance after a move "+boolString(liftYes), 1_000_000)
		depositSide(cur, bob(), market, true, 300_000)
		depositSide(cur, carol(), market, false, 300_000)
		warmUp()
		testing.SetRealm(testing.NewUserRealm(alice()))
		UpdateTwap(cross(cur), market)
		testing.SkipHeights(20)
		splitFor(cur, dave(), market, 400_000)
		swapChunks(cur, dave(), market, !liftYes, math.I64(400_000))
		aborted := 0
		// 5 seconds, 455, 905 and 1355 seconds after the move, then 1800 seconds
		// after the keeper's checkpoint.
		for _, blocks := range []int64{1, 90, 90, 90, 69} {
			testing.SkipHeights(blocks)
			p, open := TwapPriceBps(market), blockOpenBps(market)
			gap := p - open
			if gap < 0 {
				gap = -gap
			}
			testing.SetRealm(testing.NewUserRealm(mallory()))
			if gap > RebalanceToleranceBps {
				mustAbortWith(t, "rebalance at p "+strconv.FormatInt(p, 10), "lags the pool", func() {
					RebalanceBootstrapVault(cross(cur), market, zero(), 0)
				})
				aborted++
				continue
			}
			merged, yesPart := RebalanceBootstrapVault(cross(cur), market, zero(), 0)
			t.Logf("YES lifted %v: after %d refusals, p %d and block-open %d; the YES side earned %s",
				liftYes, aborted, p, open, yesPart.String())
			if aborted != 4 || gap == 0 {
				t.Fatalf("merged after %d refusals at a gap of %d", aborted, gap)
			}
			eqUint(t, "pairs merged", merged, 299_999)
			eqUint(t, "YES side's part", yesPart, 299_999*p/math.BPS)
		}
		if aborted != 4 {
			t.Fatal("the rebalance never merged")
		}
	}
}

// Item 27: the guard is inclusive, so the rebalance merges while p and the
// block-open probability differ by exactly RebalanceToleranceBps. Twin markets
// hold deposits on both sides, and Dave lifts YES on both to about 5295 once the
// first window qualifies. p averages from the bootstrap checkpoint, so the gap
// closes by less than one basis point per block and takes every value on its way
// down. At a gap of 201 the rebalance aborts on one twin, and at 200 it merges on
// the other at p. A test keeps the checkpoint of an aborted call, which a chain
// reverts, so each twin sees one call.
func TestTheRebalanceGuardIsInclusiveAt200(cur realm, t *testing.T) {
	resetRealm()
	a := bootstrap(cur, t, "Guard boundary a", 1_000_000)
	b := bootstrap(cur, t, "Guard boundary b", 1_000_000)
	for _, market := range []string{a, b} {
		depositSide(cur, bob(), market, true, 300_000)
		depositSide(cur, carol(), market, false, 300_000)
	}
	warmUp()
	for _, market := range []string{a, b} {
		splitFor(cur, dave(), market, 400_000)
		liftYes(cur, dave(), market, 5250)
	}
	tried201, tried200 := false, false
	for i := 0; i < 400 && !(tried201 && tried200); i++ {
		testing.SkipHeights(1)
		p, open := TwapPriceBps(a), blockOpenBps(a)
		if TwapPriceBps(b) != p || blockOpenBps(b) != open {
			t.Fatalf("the twins differ: p %d and %d, block-open %d and %d", p, TwapPriceBps(b), open,
				blockOpenBps(b))
		}
		if open-p < 200 && !tried200 {
			t.Fatalf("the gap skipped 200: p %d, block-open %d", p, open)
		}
		testing.SetRealm(testing.NewUserRealm(mallory()))
		if open-p == 201 && !tried201 {
			mustAbortWith(t, "rebalance at a gap of 201", "lags the pool", func() {
				RebalanceBootstrapVault(cross(cur), a, zero(), 0)
			})
			tried201 = true
		}
		if open-p == 200 && !tried200 {
			var merged, yesPart *uint256.Uint
			if exc := revive(func() {
				merged, yesPart = RebalanceBootstrapVault(cross(cur), b, zero(), 0)
			}); exc != nil {
				t.Fatalf("rebalance at a gap of 200 (p %d, block-open %d): %v", p, open, exc)
			}
			t.Logf("gap 200 (p %d, block-open %d): merged %s, YES side %s", p, open, merged.String(),
				yesPart.String())
			eqUint(t, "pairs merged", merged, 299_999)
			eqUint(t, "YES side's part", yesPart, 299_999*p/math.BPS)
			tried200 = true
		}
	}
	if !tried201 || !tried200 {
		t.Fatalf("the gap did not reach 201 and 200: %v, %v", tried201, tried200)
	}
}

// wideTimes is what TestPricesStayCorrectPast2To32Seconds compares: p before the
// close, at the close and after liquidity moves after it, the settlement, and
// whether the pool kept the block time of its last update.
type wideTimes struct {
	open, atClose, afterMoves    int64
	distributed, merged, yesSide *uint256.Uint
	fullTime                     bool
}

// wideTimeRun bootstraps a market, lifts YES half a window later, closes it
// half a window after that, moves liquidity in two later blocks and settles.
var wideTimeRun = func(cur realm, t *testing.T, desc string) wideTimes {
	market := bootstrapClosable(cur, t, desc, 1_000_000)
	depositSide(cur, bob(), market, true, 300_000)
	depositSide(cur, carol(), market, false, 100_000)
	pay(cur, alice(), 100_000)
	FundBudget(cross(cur), market, 100_000)
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(MinTwapInterval / 10)
	pay(cur, dave(), 100_000)
	Buy(cross(cur), market, true, 100_000, 0, dave())
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(MinTwapInterval / 10)
	out := wideTimes{open: TwapPriceBps(market)}
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	out.atClose = TwapPriceBps(market)

	poolId, _ := poolFor(market)
	m := pamm.GetMarket(market)
	lp := shares.BalanceOf(alice(), amm.LpId(poolId))
	testing.SkipHeights(1)
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.RemoveLiquidity(cross(cur), alice(), poolId, math.Div(lp, math.I64(3)), zero(), zero(), alice())
	testing.SkipHeights(1_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.AddLiquidity(cross(cur), alice(), m.Id, m.NoId, FeeIdOf(market), math.I64(12_345), math.I64(12_345),
		zero(), zero(), alice())
	out.fullTime = amm.TimestampLast(poolId) == nowUnix()
	out.afterMoves = TwapPriceBps(market)
	out.distributed, out.merged = SettleRebalanceBudget(cross(cur), market)
	out.yesSide = getVault(market).yes.collateral.Clone()
	return out
}

// Item 28: the pool keeps its times as full seconds, so the accumulator and its
// value at the close stay correct past 2^32 seconds. The same sequence runs at
// the usual test time and again with the clock moved so that the market
// bootstraps 1,000 seconds before 2^32: its window at the close spans 2^32, and
// the close and every update after it lie past it. Both runs give the same
// prices and the same settlement. Before the change the pool kept its times
// modulo 2^32, and the first liquidity move after a close past 2^32 broke the
// value at the close.
func TestPricesStayCorrectPast2To32Seconds(cur realm, t *testing.T) {
	resetRealm()
	usual := wideTimeRun(cur, t, "Times before 2^32")
	ctx := testing.GetContext()
	testing.SetContext(testing.Context{Height: ctx.Height + 1, Time: time.Unix(1<<32-1_000, 0)})
	wide := wideTimeRun(cur, t, "Times past 2^32")
	t.Logf("p before the close %d and %d, at the close %d and %d, after the liquidity moves %d and %d",
		usual.open, wide.open, usual.atClose, wide.atClose, usual.afterMoves, wide.afterMoves)
	if usual.open <= 5000 || usual.afterMoves != usual.atClose || !usual.fullTime || !wide.fullTime {
		t.Fatalf("usual run: p %d, %d at the close, %d after the moves", usual.open, usual.atClose,
			usual.afterMoves)
	}
	if wide.open != usual.open || wide.atClose != usual.atClose || wide.afterMoves != usual.afterMoves ||
		!wide.distributed.Eq(usual.distributed) || !wide.merged.Eq(usual.merged) ||
		!wide.yesSide.Eq(usual.yesSide) {
		t.Fatalf("past 2^32: p %d, %d at the close, %d after the moves, YES side %s; before: %d, %d, %d, %s",
			wide.open, wide.atClose, wide.afterMoves, wide.yesSide.String(),
			usual.open, usual.atClose, usual.afterMoves, usual.yesSide.String())
	}
}
