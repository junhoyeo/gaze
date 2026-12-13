package router

import (
	"strconv"
	"testing"

	"gno.land/p/gauge/feehook"
	"gno.land/p/gauge/math"
	rmath "gno.land/p/gauge/router"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// saleImpact is the price impact the pool assigns to a swap of x of the sold
// side, the rule of amm.PriceImpactOf, on reserves r0 and r1.
func saleImpact(x, r0, r1 int64, zeroForOne, yesIsId0 bool, fee int64) int64 {
	rIn, rOut := r1, r0
	if zeroForOne {
		rIn, rOut = r0, r1
	}
	got := math.ToInt64(feehook.AmountOutExactIn(math.I64(x), math.I64(rIn), math.I64(rOut), fee))
	var r0After, r1After int64
	if zeroForOne {
		r0After, r1After = r0+x, r1-got
	} else {
		r0After, r1After = r0-got, r1+x
	}
	return feehook.PriceImpactBps(yesIsId0, math.I64(r0), math.I64(r1), math.I64(r0After),
		math.I64(r1After))
}

// saleTable lists, for every swap from 0 to n on reserves r0 and r1, its output
// and whether its price impact is within limit (0 for none).
func saleTable(n, r0, r1 int64, zeroForOne, yesIsId0 bool, fee, limit int64) ([]int64, []bool) {
	rIn, rOut := r1, r0
	if zeroForOne {
		rIn, rOut = r0, r1
	}
	outputs, allowed := make([]int64, n+1), make([]bool, n+1)
	for x := int64(0); x <= n; x++ {
		outputs[x] = math.ToInt64(feehook.AmountOutExactIn(math.I64(x), math.I64(rIn), math.I64(rOut), fee))
		allowed[x] = limit == 0 || saleImpact(x, r0, r1, zeroForOne, yesIsId0, fee) <= limit
	}
	return outputs, allowed
}

// bestSaleByScan tries every swap from 0 to sharesIn in a sale table and
// returns the smallest allowed swap that merges the most pairs, and those
// pairs.
func bestSaleByScan(sharesIn int64, outputs []int64, allowed []bool) (int64, int64) {
	bestSwap, best := int64(0), int64(0)
	for x := int64(0); x <= sharesIn; x++ {
		if !allowed[x] {
			continue
		}
		pairs := outputs[x]
		if sharesIn-x < pairs {
			pairs = sharesIn - x
		}
		if pairs > best {
			bestSwap, best = x, pairs
		}
	}
	return bestSwap, best
}

// bestSaleOnPool tries every swap from 0 to sharesIn against the pool's own
// views, amm.QuoteExactIn and amm.PriceImpactOf, and returns the smallest swap
// that merges the most pairs within the pool's impact ceiling, and those pairs.
func bestSaleOnPool(marketId string, sellYes bool, sharesIn int64) (int64, int64) {
	poolId, yesIsId0 := poolFor(marketId)
	zeroForOne := sellYes == yesIsId0
	now := nowUnix()
	limit := amm.MaxPriceImpactBps(poolId)
	bestSwap, best := int64(0), int64(0)
	for x := int64(0); x <= sharesIn; x++ {
		if limit != 0 && amm.PriceImpactOf(poolId, math.I64(x), zeroForOne, now) > limit {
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
		id := pamm.GetMarketId(desc, alice(), Denom)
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

// TestMergeSwapMatchesAScanOfEverySwap compares the planned swap with a scan
// of every swap size on small lopsided pools, in both swap directions and both
// token orders of the impact rule, without a fee and with a fee that rounds
// the input down, with and without an impact ceiling. A fee of all but the
// whole input leaves nothing to swap, so no sale has a route.
func TestMergeSwapMatchesAScanOfEverySwap(t *testing.T) {
	sales := []int64{0, 1, 2, 3, 5, 8, 13, 21, 30}
	for _, pool := range [][2]int64{{7, 13}, {101, 9}, {3, 1000}} {
		for _, fee := range []int64{0, 30} {
			for _, limit := range []int64{0, 300} {
				for _, zeroForOne := range []bool{true, false} {
					for _, yesIsId0 := range []bool{true, false} {
						if limit == 0 && !yesIsId0 {
							// The token order only matters to the impact rule.
							continue
						}
						outputs, allowed := saleTable(30, pool[0], pool[1], zeroForOne, yesIsId0, fee, limit)
						for _, s := range sales {
							swap, merged := mergeSwap(math.I64(s), math.I64(pool[0]), math.I64(pool[1]),
								zeroForOne, yesIsId0, fee, limit)
							wantSwap, wantMerged := bestSaleByScan(s, outputs, allowed)
							if math.ToInt64(swap) != wantSwap || math.ToInt64(merged) != wantMerged {
								t.Fatalf("pool %d/%d fee %d limit %d zeroForOne %v yes0 %v sale %d: swap %s merges %s, scan %d merges %d",
									pool[0], pool[1], fee, limit, zeroForOne, yesIsId0, s, swap.String(),
									merged.String(), wantSwap, wantMerged)
							}
						}
					}
				}
			}
		}
	}
	swap, merged := mergeSwap(math.I64(30), math.I64(7), math.I64(13), true, true, 9999, 0)
	if !swap.IsZero() || !merged.IsZero() {
		t.Fatalf("a 9999 bps fee merged %s with a swap of %s", merged.String(), swap.String())
	}
}

// TestMergeSwapMergesMoreThanTheRoot works through the cases that the
// truncated root of the merge quadratic (rmath.CalcSwapAmountForMerge) gets
// wrong on a pool of 1,200,000 token0 and 800,000 token1 where token0 is YES.
func TestMergeSwapMergesMoreThanTheRoot(t *testing.T) {
	r0, r1 := math.I64(1_200_000), math.I64(800_000)

	// Selling 1,000 token1 at a 75 bps fee: the root swaps 401 for 595, which
	// merges 595 and leaves 4 unsold. The fee rounds the swap input down, so
	// 403 is the best swap: its 598 cover the 597 unsold shares.
	root := rmath.CalcSwapAmountForMerge(math.I64(1_000), r1, r0, 75)
	eqUint(t, "root swap", root, 401)
	eqUint(t, "root output", feehook.AmountOutExactIn(root, r1, r0, 75), 595)
	swap, merged := mergeSwap(math.I64(1_000), r0, r1, false, true, 75, 1200)
	eqUint(t, "swap", swap, 403)
	eqUint(t, "merged", merged, 597)
	eqUint(t, "swap output", feehook.AmountOutExactIn(swap, r1, r0, 75), 598)

	// Selling 50,000 token0 at 30 bps: both swaps merge 19,665 pairs, and the
	// smaller one leaves the seller one more unsold share.
	eqUint(t, "plateau root", rmath.CalcSwapAmountForMerge(math.I64(50_000), r0, r1, 30), 30_333)
	swap, merged = mergeSwap(math.I64(50_000), r0, r1, true, true, 30, 1200)
	eqUint(t, "plateau swap", swap, 30_332)
	eqUint(t, "plateau merged", merged, 19_665)

	// Selling 600,000 token0 at 30 bps: the root swaps 400,327, a 1,273 bps
	// move that the 1,200 bps ceiling refuses, so the sale had no route. The
	// largest allowed swap is 371,727; 371,728 moves the price 1,201 bps. The
	// output is 188,772 from 371,725 on, so that swap merges as much.
	root = rmath.CalcSwapAmountForMerge(math.I64(600_000), r0, r1, 30)
	eqUint(t, "capped root", root, 400_327)
	if impact := saleImpact(400_327, 1_200_000, 800_000, true, true, 30); impact != 1273 {
		t.Fatalf("impact of the root swap: %d", impact)
	}
	if saleImpact(371_727, 1_200_000, 800_000, true, true, 30) != 1200 ||
		saleImpact(371_728, 1_200_000, 800_000, true, true, 30) != 1201 {
		t.Fatal("the ceiling does not fall between 371,727 and 371,728")
	}
	swap, merged = mergeSwap(math.I64(600_000), r0, r1, true, true, 30, 1200)
	eqUint(t, "capped swap", swap, 371_725)
	eqUint(t, "capped merged", merged, 188_772)
	eqUint(t, "output one share lower", feehook.AmountOutExactIn(math.I64(371_724), r0, r1, 30), 188_771)

	// At a 9000 bps fee the rounding moves the answer far above the root: on a
	// pool of 3 token0 and 100 token1, selling 11 token0, the root is 2, but a
	// swap below 10 keeps no input after the fee. The swap of 10 buys 25, of
	// which 1 merges with the 1 unsold share.
	eqUint(t, "high fee root", rmath.CalcSwapAmountForMerge(math.I64(11), math.I64(3), math.I64(100), 9000), 2)
	swap, merged = mergeSwap(math.I64(11), math.I64(3), math.I64(100), true, true, 9000, 0)
	eqUint(t, "high fee swap", swap, 10)
	eqUint(t, "high fee merged", merged, 1)
}

// TestMergeSwapSearchIsBounded covers a sale far larger than the pool: the
// binary searches cover 0 to 2^62 in at most 63 steps each and end at the same
// capped swap as a sale of 600,000, and without a ceiling at the swap that
// leaves one token in the pool.
func TestMergeSwapSearchIsBounded(t *testing.T) {
	r0, r1 := math.I64(1_200_000), math.I64(800_000)
	huge := new(uint256.Uint).Lsh(uint256.One(), 62)
	swap, merged := mergeSwap(huge, r0, r1, true, true, 30, 1200)
	eqUint(t, "capped swap", swap, 371_725)
	eqUint(t, "capped merged", merged, 188_772)
	swap, merged = mergeSwap(huge, r0, r1, true, true, 30, 0)
	eqUint(t, "uncapped swap", swap, 962_887_462_388)
	eqUint(t, "uncapped merged", merged, 799_999)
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

// TestSellPaysItsQuote covers direct sales on lopsided pools in both token
// orders: QuoteSell, QuoteSellWithBootstrap and Sell agree to the unit, the
// seller gets back exactly the shares the route does not merge, and a minimum
// equal to the quote passes. A minimum one unit above it aborts.
func TestSellPaysItsQuote(cur realm, t *testing.T) {
	resetRealm()
	for _, yesFirst := range []bool{true, false} {
		market := saleMarket(cur, t, "Sale route direct", yesFirst, 1_000_000, 150_000)
		noId := pamm.GetMarket(market).NoId
		splitFor(cur, bob(), market, 60_000)
		for _, sellYes := range []bool{true, false} {
			for _, s := range []int64{1_000, 25_000} {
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
				out, source := Sell(cross(cur), market, sellYes, math.I64(s), merged, bob())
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
		Sell(cross(cur), market, true, math.I64(1_000), math.Add(quoted, uint256.One()), bob())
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
			Sell(cross(cur), c.market, true, math.I64(c.amount), uint256.Zero(), bob())
		})
		eqUint(t, "shares kept", shares.BalanceOf(bob(), c.market), 10)
	}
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
	limit := amm.MaxPriceImpactBps(poolId)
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
	out, _ := Sell(cross(cur), market, true, math.I64(s), merged, bob())
	if !out.Eq(merged) || coinBalanceOf(bob())-coins != math.ToInt64(merged) {
		t.Fatalf("paid %s, quoted %s", out.String(), merged.String())
	}
	eqUint(t, "unsold shares returned", shares.BalanceOf(bob(), market),
		math.ToInt64(math.Sub(math.Sub(math.I64(s), swap), merged)))
}
