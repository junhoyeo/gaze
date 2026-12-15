package router

import (
	"strconv"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	rmath "gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// bestSaleOnPool tries every swap from 0 to sharesIn against the pool's own
// views, amm.QuoteExactIn and amm.PriceImpactOf, and returns the smallest swap
// that merges the most pairs within the pool's impact ceiling, and those pairs.
func bestSaleOnPool(marketId string, sellYes bool, sharesIn int64) (int64, int64) {
	poolId, yesIsId0 := poolFor(marketId)
	zeroForOne := sellYes == yesIsId0
	now := nowUnix()
	ceiling := amm.PriceImpactCeilingBps(poolId)
	bestSwap, best := int64(0), int64(0)
	for x := int64(0); x <= sharesIn; x++ {
		if ceiling != 0 && amm.PriceImpactOf(poolId, math.I64(x), zeroForOne, now) > ceiling {
			continue
		}
		pairs := math.ToInt64(amm.QuoteExactIn(poolId, math.I64(x), zeroForOne, now))
		if sharesIn-x < pairs {
			pairs = sharesIn - x
		}
		if pairs > best {
			bestSwap, best = x, pairs
		}
	}
	return bestSwap, best
}

// saleMarket bootstraps a market whose YES share is token0 of its pool or not,
// as yesFirst asks, and buys YES through the pool so that it leaves even odds.
// prefix keeps the market descriptions of each test apart.
var saleMarket = func(cur realm, t *testing.T, prefix string, yesFirst bool, seed, skew int64) string {
	t.Helper()
	for i := 0; i < 32; i++ {
		desc := prefix + " " + strconv.Itoa(i)
		id := pamm.GetMarketId(alice(), desc, alice(), Denom)
		if (id < pamm.GetNoId(id)) != yesFirst {
			continue
		}
		market := bootstrap(cur, t, desc, seed)
		if skew > 0 {
			testing.SetRealm(testing.NewUserRealm(alice()))
			fundRouter(skew)
			Buy(cross(cur), market, true, skew, 0, alice())
		}
		return market
	}
	t.Fatal("could not find the requested token order")
	return ""
}

// TestSellRouteMatchesThePoolViews compares the route of small sales on two
// lopsided pools, one per token order, with a scan of every swap through the
// pool's own quote and impact views, for both sides.
func TestSellRouteMatchesThePoolViews(cur realm, t *testing.T) {
	resetRealm()
	for _, yesFirst := range []bool{true, false} {
		market := saleMarket(cur, t, "Sale route views", yesFirst, 1_000_000, 150_000)
		for _, sellYes := range []bool{true, false} {
			for _, s := range []int64{1, 2, 3, 17, 40, 200} {
				swap, merged, _ := sellRoute(market, sellYes, math.I64(s))
				wantSwap, wantMerged := bestSaleOnPool(market, sellYes, s)
				if math.ToInt64(swap) != wantSwap || math.ToInt64(merged) != wantMerged {
					t.Fatalf("YES first %v, sell YES %v, sale %d: swap %s merges %s, scan %d merges %d",
						yesFirst, sellYes, s, swap.String(), merged.String(), wantSwap, wantMerged)
				}
			}
		}
	}
}

// TestSellPaysItsQuote covers direct sales of 19, 1,000 and 25,000 shares on
// lopsided pools in both token orders: QuoteSell, QuoteSellWithBootstrap and
// Sell agree to the unit, the seller gets back exactly the shares the route
// does not merge, and a minimum equal to the quote passes. A minimum one unit
// above it aborts.
func TestSellPaysItsQuote(cur realm, t *testing.T) {
	resetRealm()
	for _, yesFirst := range []bool{true, false} {
		market := saleMarket(cur, t, "Sale route direct", yesFirst, 1_000_000, 150_000)
		noId := pamm.GetMarket(market).NoId
		splitFor(cur, bob(), market, 60_000)
		for _, sellYes := range []bool{true, false} {
			for _, s := range []int64{19, 1_000, 25_000} {
				sold, other := market, noId
				if !sellYes {
					sold, other = noId, market
				}
				poolId, yesIsId0 := poolFor(market)
				swap, merged, _ := sellRoute(market, sellYes, math.I64(s))
				output := amm.QuoteExactIn(poolId, swap, sellYes == yesIsId0, nowUnix())
				full := QuoteSellWithBootstrap(market, sellYes, math.I64(s))
				if !QuoteSell(market, sellYes, math.I64(s)).Eq(merged) || !full.Collateral.Eq(merged) ||
					!full.SharesSwapped.Eq(swap) || full.Source != "amm" {
					t.Fatalf("quotes disagree with the route: %s merged, %s swapped", merged.String(),
						swap.String())
				}
				coins := coinBalanceOf(bob())
				soldBefore, otherBefore := shares.BalanceOf(bob(), sold), shares.BalanceOf(bob(), other)
				testing.SetRealm(testing.NewUserRealm(bob()))
				out, source := Sell(cross(cur), market, sellYes, s, math.ToInt64(merged), bob())
				if !out.Eq(merged) || source != "amm" || coinBalanceOf(bob())-coins != math.ToInt64(merged) {
					t.Fatalf("YES first %v, sell YES %v, sale %d: paid %s, quoted %s", yesFirst, sellYes, s,
						out.String(), merged.String())
				}
				// The seller gives the swap and the merged pairs and gets the
				// output the pairs did not use.
				eqUint(t, "sold side spent", math.Sub(soldBefore, shares.BalanceOf(bob(), sold)),
					math.ToInt64(math.Add(swap, merged)))
				eqUint(t, "other side returned", math.Sub(shares.BalanceOf(bob(), other), otherBefore),
					math.ToInt64(math.Sub(output, merged)))
			}
		}
	}

	market := saleMarket(cur, t, "Sale route minimum", true, 1_000_000, 150_000)
	splitFor(cur, bob(), market, 1_000)
	quoted := QuoteSell(market, true, math.I64(1_000))
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "a minimum above the quote", "insufficient output", func() {
		Sell(cross(cur), market, true, 1_000, math.ToInt64(quoted)+1, bob())
	})
}

// TestSellWithoutARouteAborts covers sales that merge nothing: one share that
// the fee rounds to no swap input on a funded pool, and any sale on an empty
// pool. The quotes report no route, and Sell aborts before it takes a share.
func TestSellWithoutARouteAborts(cur realm, t *testing.T) {
	resetRealm()
	market := saleMarket(cur, t, "Sale route dust", true, 1_000_000, 150_000)
	poolId, _ := poolFor(market)
	if amm.CurrentFeeBps(poolId, nowUnix()) == 0 {
		t.Fatal("the dust case needs a fee")
	}
	empty := bootstrap(cur, t, "Sale route empty pool", 0)
	splitFor(cur, bob(), market, 10)
	splitFor(cur, bob(), empty, 10)
	for _, c := range []struct {
		market string
		amount int64
	}{{market, 1}, {empty, 1}, {empty, 10}} {
		full := QuoteSellWithBootstrap(c.market, true, math.I64(c.amount))
		if !QuoteSell(c.market, true, math.I64(c.amount)).IsZero() || full.Source != "none" ||
			!full.Collateral.IsZero() {
			t.Fatalf("a sale of %d quoted a route (%s)", c.amount, full.Source)
		}
		testing.SetRealm(testing.NewUserRealm(bob()))
		mustAbortWith(t, "a sale without a route", "no route for the sale", func() {
			Sell(cross(cur), c.market, true, c.amount, 0, bob())
		})
		eqUint(t, "shares kept", shares.BalanceOf(bob(), c.market), 10)
	}
}

// TestSaleQuotesRefuseSharesAboveTheInt64Range covers sales of more than
// 2^63 - 1 shares, which have no route: QuoteSell and QuoteSellWithBootstrap
// report none, also for the largest uint256. Sell takes an int64 amount, so it
// cannot be asked for such a sale. The largest int64 sale still has a route,
// and Sell aborts it at the transfer of the shares the seller does not hold,
// before it takes a share.
func TestSaleQuotesRefuseSharesAboveTheInt64Range(cur realm, t *testing.T) {
	resetRealm()
	market := saleMarket(cur, t, "Sale route oversized", true, 1_000_000, 0)
	largest := math.I64(9_223_372_036_854_775_807)
	if QuoteSell(market, true, largest).IsZero() {
		t.Fatal("the largest int64 sale has no route")
	}
	above := math.Add(largest, uint256.One())
	for _, s := range []*uint256.Uint{above, new(uint256.Uint).SetAllOne()} {
		full := QuoteSellWithBootstrap(market, true, s)
		if !QuoteSell(market, true, s).IsZero() || full.Source != "none" || !full.Collateral.IsZero() ||
			!full.SharesSwapped.IsZero() {
			t.Fatalf("a sale of %s quoted a route (%s)", s.String(), full.Source)
		}
	}
	splitFor(cur, bob(), market, 10)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "a sale of the largest int64", "transfer exceeds balance", func() {
		Sell(cross(cur), market, true, math.ToInt64(largest), 0, bob())
	})
	eqUint(t, "shares kept", shares.BalanceOf(bob(), market), 10)
}

// TestSellTakesTheLargestOutputUnderTheCeiling covers a sale whose best swap
// would breach the pool's price impact ceiling, which had no route before: the
// route takes the smallest swap with the largest output the ceiling allows, the
// pool accepts it, and the seller gets back the shares it does not merge.
func TestSellTakesTheLargestOutputUnderTheCeiling(cur realm, t *testing.T) {
	resetRealm()
	market := saleMarket(cur, t, "Sale route ceiling", true, 1_000_000, 0)
	const s = 900_000
	splitFor(cur, bob(), market, s)
	poolId, yesIsId0 := poolFor(market)
	zeroForOne := yesIsId0
	now := nowUnix()
	limit := amm.PriceImpactCeilingBps(poolId)
	if limit == 0 {
		t.Fatal("the pool has no impact ceiling")
	}
	r0, r1 := amm.Reserves(poolId)
	rIn, rOut := r1, r0
	if zeroForOne {
		rIn, rOut = r0, r1
	}
	root := rmath.CalcSwapAmountForMerge(math.I64(s), rIn, rOut, amm.CurrentFeeBps(poolId, now))
	if amm.PriceImpactOf(poolId, root, zeroForOne, now) <= limit {
		t.Fatal("the root swap fits under the ceiling, so this sale does not test it")
	}

	swap, merged, _ := sellRoute(market, true, math.I64(s))
	quote := func(x *uint256.Uint) *uint256.Uint { return amm.QuoteExactIn(poolId, x, zeroForOne, now) }
	if amm.PriceImpactOf(poolId, swap, zeroForOne, now) > limit || !quote(swap).Eq(merged) ||
		!quote(math.Sub(swap, uint256.One())).Lt(merged) {
		t.Fatalf("swap %s merging %s is not the first swap with its output under the ceiling",
			swap.String(), merged.String())
	}
	// The first swap with more output is above the ceiling.
	next := math.Add(swap, uint256.One())
	for quote(next).Eq(merged) {
		next = math.Add(next, uint256.One())
	}
	if amm.PriceImpactOf(poolId, next, zeroForOne, now) <= limit {
		t.Fatalf("swap %s gets more output under the ceiling", next.String())
	}

	coins := coinBalanceOf(bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	out, _ := Sell(cross(cur), market, true, s, math.ToInt64(merged), bob())
	if !out.Eq(merged) || coinBalanceOf(bob())-coins != math.ToInt64(merged) {
		t.Fatalf("paid %s, quoted %s", out.String(), merged.String())
	}
	eqUint(t, "unsold shares returned", shares.BalanceOf(bob(), market),
		math.ToInt64(math.Sub(math.Sub(math.I64(s), swap), merged)))
}

// TestSellIgnoresALimitThePoolDoesNotEnforce covers the sale of
// TestSellTakesTheLargestOutputUnderTheCeiling on a pool whose policy keeps
// its 1,200 bps price impact limit with the price impact flag off, so the pool
// enforces no ceiling. The route plans the sale without one: it merges more
// than the limit would let it, the pool accepts the swap that moves the price
// further, and Sell pays the quote.
func TestSellIgnoresALimitThePoolDoesNotEnforce(cur realm, t *testing.T) {
	resetRealm()
	market := saleMarket(cur, t, "Sale route flag off", true, 1_000_000, 0)
	const s = 900_000
	splitFor(cur, bob(), market, s)
	poolId, yesIsId0 := poolFor(market)
	zeroForOne := yesIsId0
	cfg := pamm.GetMarketFeeConfig(market)
	cfg.Flags = cfg.Flags &^ feehook.FlagPriceImpact
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	amm.SetPolicy(cross(cur), poolId, cfg)
	limit := amm.MaxPriceImpactBps(poolId)
	if limit == 0 || amm.PriceImpactCeilingBps(poolId) != 0 {
		t.Fatalf("configured limit %d, ceiling %d", limit, amm.PriceImpactCeilingBps(poolId))
	}

	now := nowUnix()
	r0, r1 := amm.Reserves(poolId)
	fee := amm.CurrentFeeBps(poolId, now)
	swap, merged, _ := sellRoute(market, true, math.I64(s))
	wantSwap, wantMerged := rmath.MergeSwap(math.I64(s), r0, r1, zeroForOne, yesIsId0, fee, 0)
	_, cappedMerged := rmath.MergeSwap(math.I64(s), r0, r1, zeroForOne, yesIsId0, fee, limit)
	if !swap.Eq(wantSwap) || !merged.Eq(wantMerged) || !cappedMerged.Lt(merged) ||
		amm.PriceImpactOf(poolId, swap, zeroForOne, now) <= limit {
		t.Fatalf("swap %s merges %s; without a ceiling %s merges %s; under the limit %s",
			swap.String(), merged.String(), wantSwap.String(), wantMerged.String(), cappedMerged.String())
	}
	if !QuoteSell(market, true, math.I64(s)).Eq(merged) {
		t.Fatal("the quote differs from the route")
	}

	coins := coinBalanceOf(bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	out, _ := Sell(cross(cur), market, true, s, math.ToInt64(merged), bob())
	if !out.Eq(merged) || coinBalanceOf(bob())-coins != math.ToInt64(merged) {
		t.Fatalf("paid %s, quoted %s", out.String(), merged.String())
	}
	eqUint(t, "unsold shares returned", shares.BalanceOf(bob(), market),
		math.ToInt64(math.Sub(math.Sub(math.I64(s), swap), merged)))
}
