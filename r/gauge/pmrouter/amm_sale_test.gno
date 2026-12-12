package pmrouter

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/shares"
)

// skewedMarket seeds 10,000 shares per side and swaps 600 NO into the pool,
// leaving reserves of 9,439 YES and 10,600 NO.
var skewedMarket = func(cur realm, t *testing.T, desc string) string {
	t.Helper()
	marketId := newMarket(cur, t, desc, 10_000)
	mintShares(cur, t, marketId, 600, carol())
	testing.SetRealm(testing.NewUserRealm(carol()))
	SwapShares(cross(cur), marketId, false, math.I64(600), zero(), carol())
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

func TestAmmSaleTakesTheBestSplit(cur realm, t *testing.T) {
	resetRealm()
	marketId := skewedMarket(cur, t, "AMM sale best split")
	noId := tokenId(marketId, false)
	// A swap of 9 yields 8 NO and merges 8 pairs. A swap of 10 yields 10 NO
	// and merges 9, which no other swap size beats.
	eqUint(t, "exhaustive optimum", math.I64(bestYesSale(marketId, 19)), 9)

	mintShares(cur, t, marketId, 19, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	before := coinOf(bob())
	total, book := FillOrdersThenSwap(cross(cur), marketId, true, false, math.I64(19),
		zero(), zero(), bob(), 0)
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
	total, _ := FillOrdersThenSwap(cross(cur), marketId, true, false, math.I64(19),
		zero(), math.I64(9), bob(), 0)
	eqUint(t, "sale proceeds", total, 9)
}
