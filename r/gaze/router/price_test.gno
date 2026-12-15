package router

import (
	"chain"
	"strconv"
	"testing"
	"time"

	poolmath "gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// Helpers for the price tests, and the tests of the time weighted price of
// TwapPriceBps. p is the average of the pool's YES probability accumulator
// over a window of MinTwapInterval to 2 * MinTwapInterval seconds that starts
// at a checkpoint. The price is informational: the vault sells at its offer
// price (pricewindow_test.gno).

// swapPool sells amount of one side of a market's pool for the other side, from
// who's own shares, as a user can in a MsgRun through amm.SwapExactIn.
var swapPool = func(cur realm, who address, market string, sellYes bool, amount *uint256.Uint) *uint256.Uint {
	testing.SetRealm(testing.NewUserRealm(who))
	poolId, yesIs0 := poolFor(market)
	return amm.SwapExactIn(cross(cur), who, poolId, math.ToInt64(amount), 0, sellYes == yesIs0, who)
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
// ceiling of 1200, and returns the NO sold and the YES the pool paid. Each swap
// grows the NO reserve by a fraction that moves the price about 100 basis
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

// pushYesTo sells YES from who's shares into a market's pool until the YES
// spot is at most target, in swaps under the price impact ceiling, and returns
// the YES sold and the NO received.
var pushYesTo = func(cur realm, who address, market string, target int64) (*uint256.Uint, *uint256.Uint) {
	poolId, yesIs0 := poolFor(market)
	yesIn, noOut := zero(), zero()
	for yesSpot(market) > target {
		r0, r1 := amm.Reserves(poolId)
		yesR, noR := r0, r1
		if !yesIs0 {
			yesR, noR = r1, r0
		}
		// Without fees the YES reserve at probability P is sqrt(k (1 - P) / P).
		want := math.Sqrt(math.MulDiv(math.Mul(yesR, noR), math.I64(math.BPS-target), math.I64(target)))
		amount := zero()
		if want.Gt(yesR) {
			amount = math.Sub(want, yesR)
		}
		step := math.Div(yesR, math.I64(20_000))
		if amount.Lt(step) {
			amount = step
		}
		if amount.IsZero() {
			amount = math.I64(1)
		}
		for amm.PriceImpactOf(poolId, amount, yesIs0, nowUnix()) > 1150 {
			amount = math.Div(amount, math.I64(2))
		}
		noOut = math.Add(noOut, swapPool(cur, who, market, true, amount))
		yesIn = math.Add(yesIn, amount)
	}
	return yesIn, noOut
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

// sideBps returns the price of one side for a YES price.
func sideBps(yesBps int64, isYes bool) int64 {
	if isYes {
		return yesBps
	}
	return math.BPS - yesBps
}

// priceTwins bootstraps two markets in one block with the same pool, warms
// both up and returns their bootstrap time. Each test trades on the second
// market and compares it with the first. Both pools were seeded at the
// bootstrap checkpoint, where their accumulators read zero.
var priceTwins = func(cur realm, t *testing.T, desc string) (string, string, int64) {
	t.Helper()
	start := nowUnix()
	markets := []string{}
	for _, name := range []string{" plain", " traded"} {
		market := bootstrapClosable(cur, t, desc+name, 1_000_000)
		if !yesCumulative(market).IsZero() {
			t.Fatal("a freshly seeded pool has an accumulator")
		}
		markets = append(markets, market)
	}
	warmUp()
	return markets[0], markets[1], start
}

// A checkpoint stores the accumulator, never a price. Two pools take the same
// swaps in one block, a lift and its undo. A checkpoint recorded while one pool
// is lifted and a checkpoint recorded after the other is restored give the same
// prices for the next hour. A lift that lasts a block shows in later prices
// exactly as the accumulator recorded its five seconds.
func TestACheckpointRecordedAfterASwapStoresNoPrice(cur realm, t *testing.T) {
	resetRealm()
	plain, traded, _ := priceTwins(cur, t, "Checkpoint after a swap")
	for _, market := range []string{traded, plain} {
		splitFor(cur, dave(), market, 500_000)
		yesGot := swapChunks(cur, dave(), market, false, math.I64(400_000))
		if market == traded {
			if spot := yesSpot(market); spot < 6000 {
				t.Fatalf("the swap left YES at %d", spot)
			}
			testing.SetRealm(testing.NewUserRealm(dave()))
			UpdateTwap(cross(cur), market)
		}
		swapChunks(cur, dave(), market, true, yesGot)
		if market == plain {
			testing.SetRealm(testing.NewUserRealm(dave()))
			UpdateTwap(cross(cur), market)
		}
	}
	if !yesRate(traded).Eq(yesRate(plain)) {
		t.Fatal("the two pools ended the block at different prices")
	}
	for i := int64(1); i <= 6; i++ {
		testing.SkipHeights(MinTwapInterval / 30)
		if pT, pP := TwapPriceBps(traded), TwapPriceBps(plain); pT != pP || pT == 0 {
			t.Fatalf("%d seconds after the checkpoints: price %d, %d without the lift", i*MinTwapInterval/6, pT, pP)
		}
	}

	// A lift that lasts one block after the checkpoint. The next window that
	// starts at this checkpoint holds the five lifted seconds.
	splitFor(cur, dave(), traded, 500_000)
	yesGot := swapChunks(cur, dave(), traded, false, math.I64(400_000))
	testing.SetRealm(testing.NewUserRealm(dave()))
	UpdateTwap(cross(cur), traded)
	checkpointAt, checkpointValue := nowUnix(), yesCumulative(traded)
	testing.SkipHeights(1)
	swapChunks(cur, dave(), traded, true, yesGot)
	testing.SkipHeights(MinTwapInterval/5 - 1)
	want := ClampPrice(poolmath.TwapBetween(checkpointValue, yesCumulative(traded), checkpointAt, nowUnix()))
	if got := TwapPriceBps(traded); got != want {
		t.Fatalf("price %d, the accumulator gives %d", got, want)
	}
}

// The pool accumulates the YES probability, which lies in [0, 1], so a price
// held for one block moves p by at most one block's share of the window,
// 10000 * 5 / 1800 basis points rounded up, however far it moves the pool.
// Lifts of a 1,000,000 pool to YES 7000, 9900 and 9999 each last the block
// before the first window qualifies.
func TestAPriceHeldForOneBlockMovesTheTwapByAtMostItsShareOfTheWindow(cur realm, t *testing.T) {
	bound := oneBlockShare(MinTwapInterval)
	for _, target := range []int64{7000, 9900, 9999} {
		resetRealm()
		suffix := strconv.FormatInt(target, 10)
		plain := bootstrap(cur, t, "One block plain "+suffix, 1_000_000)
		lifted := bootstrap(cur, t, "One block lifted "+suffix, 1_000_000)
		testing.SkipHeights(MinTwapInterval/5 - 1)
		splitFor(cur, dave(), lifted, 400_000_000)
		sold, _ := liftYes(cur, dave(), lifted, target)
		spot := yesSpot(lifted)
		extra := math.Mul(math.Sub(yesRate(lifted), yesRate(plain)), math.I64(5))
		testing.SkipHeights(1)
		if !math.Sub(yesCumulative(lifted), yesCumulative(plain)).Eq(extra) {
			t.Fatal("the accumulators differ by more than the lifted rate for five seconds")
		}
		pL, pP := TwapPriceBps(lifted), TwapPriceBps(plain)
		t.Logf("%s NO lift YES to %d for one block: p %d, %d without", sold.String(), spot, pL, pP)
		if spot < target || pP != 5000 || pL <= pP || pL-pP > bound {
			t.Fatalf("p %d after one block at YES %d, %d without; the bound is %d", pL, spot, pP, bound)
		}
	}
}

// After the close the TWAP's window ends at the close. Checkpoint attempts,
// liquidity moves and time after the close leave p as it was at the close, and
// swaps are halted. A market that closes before its bootstrap checkpoint is
// MinTwapInterval old has no window at the close and reads 0 after it.
func TestTheTwapAfterTheCloseEndsAtTheClose(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Window ends at the close", 1_000_000)
	early := bootstrapClosable(cur, t, "Closes before its first window", 1_000_000)

	// Half a window after bootstrap a buy lifts YES, and the resolver closes
	// the market half a window later. The window from the bootstrap checkpoint
	// to the close holds even odds and the lifted price for equal times.
	testing.SkipHeights(MinTwapInterval / 10)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), early)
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
	if got := TwapPriceBps(early); got != 0 {
		t.Fatalf("a market closed before its first window reads %d", got)
	}

	// After the close: a checkpoint attempt, liquidity that leaves and comes
	// back in amounts that round, time, and a swap that the pool halts.
	UpdateTwap(cross(cur), market)
	rate := yesRate(market)
	m := pamm.GetMarket(market)
	poolId, _ := poolFor(market)
	lp := shares.BalanceOf(alice(), amm.LpId(poolId))
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.RemoveLiquidity(cross(cur), alice(), poolId, math.ToInt64(math.Div(lp, math.I64(3))), 0, 0, alice())
	testing.SkipHeights(1_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.AddLiquidity(cross(cur), alice(), m.Id, m.NoId, FeeIdOf(market), 12_345, 12_345,
		0, 0, alice())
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
	if got := TwapPriceBps(early); got != 0 {
		t.Fatalf("the early market reads %d long after its close", got)
	}
}

// A read of the TWAP long after the close still uses the window that ends at
// the close: three windows later, when no checkpoint lies within 2 *
// MinTwapInterval of the block time, the price is what it was at the close.
func TestALateReadOfTheTwapUsesTheWindowAtTheClose(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Late read", 1_000_000)
	warmUp()
	splitFor(cur, dave(), market, 500_000)
	swapChunks(cur, dave(), market, false, math.I64(400_000))
	if spot := yesSpot(market); spot < 6000 {
		t.Fatalf("the swap left YES at %d", spot)
	}
	testing.SkipHeights(MinTwapInterval / 10)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	p := TwapPriceBps(market)
	if p <= 5000 {
		t.Fatalf("price %d at the close", p)
	}
	testing.SkipHeights(3 * MinTwapInterval / 5)
	if got := TwapPriceBps(market); got != p {
		t.Fatalf("price %d three windows after the close, %d at the close", got, p)
	}
}

// wideTimes is what TestPricesStayCorrectPast2To32Seconds compares: the vault's
// offer of each side before the close, the TWAP before the close, at the close
// and after liquidity moves after it, the budget allocated at settlement and
// the YES side's pot, and whether the pool kept the block time of its last
// update.
type wideTimes struct {
	yesOffer, noOffer         int64
	open, atClose, afterMoves int64
	allocated, yesPot         *uint256.Uint
	fullTime                  bool
}

// wideTimeRun bootstraps a market with deposits on both sides and a budget,
// lifts YES through the pool half a window later, before the vault sells, and
// half a window after that, when the pool's window is full, reads the vault's
// offers and closes the market. It then moves liquidity in two later blocks
// and settles.
var wideTimeRun = func(cur realm, t *testing.T, desc string) wideTimes {
	market := bootstrapClosable(cur, t, desc, 1_000_000)
	depositSide(cur, bob(), market, true, 300_000)
	depositSide(cur, carol(), market, false, 100_000)
	pay(cur, alice(), 100_000)
	FundBudget(cross(cur), market, 100_000)
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(MinTwapInterval / 10)
	pay(cur, dave(), 100_000)
	if _, source := Buy(cross(cur), market, true, 100_000, 0, dave()); source != "amm" {
		t.Fatalf("the lift went to %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(MinTwapInterval / 10)
	out := wideTimes{open: TwapPriceBps(market)}
	out.yesOffer, _ = vaultOffer(market, true)
	out.noOffer, _ = vaultOffer(market, false)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	out.atClose = TwapPriceBps(market)

	poolId, _ := poolFor(market)
	m := pamm.GetMarket(market)
	lp := shares.BalanceOf(alice(), amm.LpId(poolId))
	testing.SkipHeights(1)
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.RemoveLiquidity(cross(cur), alice(), poolId, math.ToInt64(math.Div(lp, math.I64(3))), 0, 0, alice())
	testing.SkipHeights(1_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.AddLiquidity(cross(cur), alice(), m.Id, m.NoId, FeeIdOf(market), 12_345, 12_345,
		0, 0, alice())
	out.fullTime = amm.TimestampLast(poolId) == nowUnix()
	out.afterMoves = TwapPriceBps(market)
	out.allocated, _ = SettleRebalanceBudget(cross(cur), market)
	out.yesPot = getVault(market).yes.budgetRemaining()
	return out
}

// The pool keeps its times as full seconds, so its window, its accumulator and
// its value at the close stay correct past 2^32 seconds (VAULT-SPEC section 7).
// The same sequence runs at the usual test time and again with the clock moved
// so that the market bootstraps 1,000 seconds before 2^32: its window and the
// TWAP's window at the close span 2^32, and the close and every update after
// it lie past it. Both runs give the same offers, prices and budget
// allocation.
func TestPricesStayCorrectPast2To32Seconds(cur realm, t *testing.T) {
	resetRealm()
	usual := wideTimeRun(cur, t, "Times before 2^32")
	ctx := testing.GetContext()
	testing.SetContext(testing.Context{Height: ctx.Height + 1, Time: time.Unix(1<<32-1_000, 0)})
	wide := wideTimeRun(cur, t, "Times past 2^32")
	t.Logf("offers YES %d and %d, NO %d and %d; p before the close %d and %d, at the close %d and %d, after the liquidity moves %d and %d",
		usual.yesOffer, wide.yesOffer, usual.noOffer, wide.noOffer, usual.open, wide.open,
		usual.atClose, wide.atClose, usual.afterMoves, wide.afterMoves)
	if usual.yesOffer <= 5050 || usual.noOffer != 5050 || usual.open <= 5000 ||
		usual.afterMoves != usual.atClose || !usual.fullTime || !wide.fullTime || usual.allocated.IsZero() {
		t.Fatalf("usual run: offers %d and %d, p %d, %d at the close, %d after the moves", usual.yesOffer,
			usual.noOffer, usual.open, usual.atClose, usual.afterMoves)
	}
	if wide.yesOffer != usual.yesOffer || wide.noOffer != usual.noOffer || wide.open != usual.open ||
		wide.atClose != usual.atClose || wide.afterMoves != usual.afterMoves ||
		!wide.allocated.Eq(usual.allocated) || !wide.yesPot.Eq(usual.yesPot) {
		t.Fatalf("past 2^32: p %d, %d at the close, %d after the moves, YES pot %s; before: %d, %d, %d, %s",
			wide.open, wide.atClose, wide.afterMoves, wide.yesPot.String(),
			usual.open, usual.atClose, usual.afterMoves, usual.yesPot.String())
	}
}
