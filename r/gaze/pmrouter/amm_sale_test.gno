package pmrouter

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	rmath "gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// skewedMarket seeds 10,000 shares per side and swaps 600 NO into the pool,
// leaving reserves of 9,439 YES and 10,600 NO.
var skewedMarket = func(cur realm, t *testing.T, desc string) string {
	t.Helper()
	marketId := newMarket(cur, t, desc, 10_000)
	mintShares(cur, t, marketId, 600, carol())
	testing.SetRealm(testing.NewUserRealm(carol()))
	SwapShares(cross(cur), marketId, false, 600, 0, carol())
	return marketId
}

// bestYesSale tries every swap size and returns the most complete pairs that
// a sale of amount YES shares can merge.
func bestYesSale(marketId string, amount int64) int64 {
	poolId := poolIdOf(marketId)
	zeroForOne := tokenId(marketId, true) < tokenId(marketId, false)
	best := int64(0)
	for s := int64(0); s <= amount; s++ {
		pairs := math.ToInt64(amm.QuoteExactIn(poolId, math.I64(s), zeroForOne, nowUnix()))
		if pairs > amount-s {
			pairs = amount - s
		}
		if pairs > best {
			best = pairs
		}
	}
	return best
}

// planYesSale is the plan of a sale of amount YES shares on the pool's current
// state under the given price impact ceiling, the swap and the pairs.
func planYesSale(marketId string, amount, ceiling int64) (*uint256.Uint, *uint256.Uint) {
	poolId := poolIdOf(marketId)
	yesIsToken0 := marketId < tokenId(marketId, false)
	r0, r1 := amm.Reserves(poolId)
	return rmath.MergeSwap(math.I64(amount), r0, r1, yesIsToken0, yesIsToken0,
		amm.CurrentFeeBps(poolId, nowUnix()), ceiling)
}

func TestAmmSaleTakesTheBestSplit(cur realm, t *testing.T) {
	resetRealm()
	marketId := skewedMarket(cur, t, "AMM sale best split")
	noId := tokenId(marketId, false)
	// A swap of 9 yields 8 NO and merges 8 pairs. A swap of 10 yields 10 NO
	// and merges 9, which no other swap size beats. The plan of the sale on
	// the pool's state is that swap.
	eqUint(t, "exhaustive optimum", math.I64(bestYesSale(marketId, 19)), 9)
	swap, pairs := planYesSale(marketId, 19, amm.PriceImpactCeilingBps(poolIdOf(marketId)))
	eqUint(t, "planned swap", swap, 10)
	eqUint(t, "planned pairs", pairs, 9)

	mintShares(cur, t, marketId, 19, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	before := coinOf(bob())
	total, book := FillOrdersThenSwap(cross(cur), marketId, true, false, 19,
		0, 0, 0, bob(), 0)
	eqUint(t, "sale proceeds", total, 9)
	eqUint(t, "book shares", book, 0)
	if coinOf(bob())-before != 9 {
		t.Fatalf("seller received %d", coinOf(bob())-before)
	}
	eqUint(t, "seller yes", shares.BalanceOf(bob(), marketId), 0)
	eqUint(t, "seller no", shares.BalanceOf(bob(), noId), 20)
}

func TestAmmSaleMeetsAMinimumReachableAtTheOptimum(cur realm, t *testing.T) {
	resetRealm()
	marketId := skewedMarket(cur, t, "AMM sale minimum output")
	mintShares(cur, t, marketId, 19, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	total, _ := FillOrdersThenSwap(cross(cur), marketId, true, false, 19,
		0, 0, 9, bob(), 0)
	eqUint(t, "sale proceeds", total, 9)
}

// TestAmmSaleStaysUnderThePriceImpactCeiling covers a sale of 6,000 YES on a
// pool of 10,000 per side, whose best swap moves the price more than the
// pool's 1,200 bps ceiling, so the pool refused it and the whole route
// aborted. The AMM part now takes the smallest swap with the most output the
// ceiling allows and pays its pairs to a minimum equal to them. The seller
// keeps the shares the swap and the pairs do not use. On a second pool of the
// same state, a minimum one unit above the pairs aborts.
func TestAmmSaleStaysUnderThePriceImpactCeiling(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "AMM sale ceiling", 10_000)
	mintShares(cur, t, marketId, 6_000, bob())
	noId := tokenId(marketId, false)
	poolId := poolIdOf(marketId)
	zeroForOne := marketId < noId
	now := nowUnix()
	ceiling := amm.PriceImpactCeilingBps(poolId)
	if ceiling == 0 {
		t.Fatal("the pool has no price impact ceiling")
	}
	best, _ := planYesSale(marketId, 6_000, 0)
	if amm.PriceImpactOf(poolId, best, zeroForOne, now) <= ceiling {
		t.Fatal("the best swap fits under the ceiling, so this sale does not test it")
	}

	swap, pairs := planYesSale(marketId, 6_000, ceiling)
	quote := func(x *uint256.Uint) *uint256.Uint { return amm.QuoteExactIn(poolId, x, zeroForOne, now) }
	if amm.PriceImpactOf(poolId, swap, zeroForOne, now) > ceiling || !quote(swap).Eq(pairs) ||
		!quote(math.Sub(swap, uint256.One())).Lt(pairs) {
		t.Fatalf("swap %s merging %s is not the first swap with its output under the ceiling",
			swap.String(), pairs.String())
	}
	next := math.Add(swap, uint256.One())
	for quote(next).Eq(pairs) {
		next = math.Add(next, uint256.One())
	}
	if amm.PriceImpactOf(poolId, next, zeroForOne, now) <= ceiling {
		t.Fatalf("swap %s gets more output under the ceiling", next.String())
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	before := coinOf(bob())
	total, book := FillOrdersThenSwap(cross(cur), marketId, true, false, 6_000,
		0, 0, math.ToInt64(pairs), bob(), 0)
	eqUint(t, "sale proceeds", total, math.ToInt64(pairs))
	eqUint(t, "book shares", book, 0)
	if coinOf(bob())-before != math.ToInt64(pairs) {
		t.Fatalf("seller received %d", coinOf(bob())-before)
	}
	eqUint(t, "seller keeps the unsold yes", shares.BalanceOf(bob(), marketId),
		6_000-math.ToInt64(swap)-math.ToInt64(pairs))
	eqUint(t, "seller no", shares.BalanceOf(bob(), noId), 6_000)

	second := newMarket(cur, t, "AMM sale ceiling minimum", 10_000)
	mintShares(cur, t, second, 6_000, bob())
	_, pairs = planYesSale(second, 6_000, ceiling)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "a minimum above the planned pairs", "insufficient output", func() {
		FillOrdersThenSwap(cross(cur), second, true, false, 6_000, 0, 0, math.ToInt64(pairs)+1, bob(), 0)
	})
}

// TestAmmSaleIgnoresALimitThePoolDoesNotEnforce covers the sale of
// TestAmmSaleStaysUnderThePriceImpactCeiling on a pool whose policy keeps its
// 1,200 bps limit with the price impact flag off, so the pool enforces no
// ceiling. The AMM part takes the best swap without a ceiling, which merges
// more than the limit would let it.
func TestAmmSaleIgnoresALimitThePoolDoesNotEnforce(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "AMM sale flag off", 10_000)
	mintShares(cur, t, marketId, 6_000, bob())
	noId := tokenId(marketId, false)
	poolId := poolIdOf(marketId)
	cfg := pamm.GetMarketFeeConfig(marketId)
	cfg.Flags = cfg.Flags &^ feehook.FlagPriceImpact
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	amm.SetPolicy(cross(cur), poolId, cfg)
	limit := amm.MaxPriceImpactBps(poolId)
	if limit == 0 || amm.PriceImpactCeilingBps(poolId) != 0 {
		t.Fatalf("configured limit %d, ceiling %d", limit, amm.PriceImpactCeilingBps(poolId))
	}

	zeroForOne := marketId < noId
	now := nowUnix()
	swap, pairs := planYesSale(marketId, 6_000, 0)
	_, capped := planYesSale(marketId, 6_000, limit)
	if !capped.Lt(pairs) || amm.PriceImpactOf(poolId, swap, zeroForOne, now) <= limit {
		t.Fatalf("swap %s merges %s, under the limit %s", swap.String(), pairs.String(), capped.String())
	}
	output := amm.QuoteExactIn(poolId, swap, zeroForOne, now)

	testing.SetRealm(testing.NewUserRealm(bob()))
	total, _ := FillOrdersThenSwap(cross(cur), marketId, true, false, 6_000,
		0, 0, math.ToInt64(pairs), bob(), 0)
	eqUint(t, "sale proceeds", total, math.ToInt64(pairs))
	eqUint(t, "seller yes", shares.BalanceOf(bob(), marketId), 6_000-math.ToInt64(swap)-math.ToInt64(pairs))
	eqUint(t, "seller no", shares.BalanceOf(bob(), noId), 6_000+math.ToInt64(output)-math.ToInt64(pairs))
}
