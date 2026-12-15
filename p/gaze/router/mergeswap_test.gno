package router

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
)

func eqUint(t *testing.T, label string, got *uint256.Uint, want int64) {
	t.Helper()
	if !got.Eq(math.I64(want)) {
		t.Fatalf("%s: got %s, want %d", label, got.String(), want)
	}
}

// saleImpact is the price impact the pool assigns to a swap of x of the sold
// side, the rule of amm.PriceImpactOf, on reserves r0 and r1.
func saleImpact(x, r0, r1 int64, zeroForOne, yesIsToken0 bool, fee int64) int64 {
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
	return feehook.PriceImpactBps(yesIsToken0, math.I64(r0), math.I64(r1), math.I64(r0After),
		math.I64(r1After))
}

// saleTable lists, for every swap from 0 to n on reserves r0 and r1, its output
// and whether its price impact is within ceiling (0 for none).
func saleTable(n, r0, r1 int64, zeroForOne, yesIsToken0 bool, fee, ceiling int64) ([]int64, []bool) {
	rIn, rOut := r1, r0
	if zeroForOne {
		rIn, rOut = r0, r1
	}
	outputs, allowed := make([]int64, n+1), make([]bool, n+1)
	for x := int64(0); x <= n; x++ {
		outputs[x] = math.ToInt64(feehook.AmountOutExactIn(math.I64(x), math.I64(rIn), math.I64(rOut), fee))
		allowed[x] = ceiling == 0 || saleImpact(x, r0, r1, zeroForOne, yesIsToken0, fee) <= ceiling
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

// TestMergeSwapMatchesAScanOfEverySwap compares the planned swap with a scan
// of every swap size on small lopsided pools, in both swap directions and both
// token orders of the impact rule, without a fee and with a fee that rounds
// the input down, with and without an impact ceiling. A fee of all but the
// whole input leaves nothing to swap, so no sale has a route.
func TestMergeSwapMatchesAScanOfEverySwap(t *testing.T) {
	sales := []int64{0, 1, 2, 3, 5, 8, 13, 21, 30}
	for _, pool := range [][2]int64{{7, 13}, {101, 9}, {3, 1000}} {
		for _, fee := range []int64{0, 30} {
			for _, ceiling := range []int64{0, 300} {
				for _, zeroForOne := range []bool{true, false} {
					for _, yesIsToken0 := range []bool{true, false} {
						if ceiling == 0 && !yesIsToken0 {
							// The token order only matters to the impact rule.
							continue
						}
						outputs, allowed := saleTable(30, pool[0], pool[1], zeroForOne, yesIsToken0, fee, ceiling)
						for _, s := range sales {
							swap, merged := MergeSwap(math.I64(s), math.I64(pool[0]), math.I64(pool[1]),
								zeroForOne, yesIsToken0, fee, ceiling)
							wantSwap, wantMerged := bestSaleByScan(s, outputs, allowed)
							if math.ToInt64(swap) != wantSwap || math.ToInt64(merged) != wantMerged {
								t.Fatalf("pool %d/%d fee %d ceiling %d zeroForOne %v yes0 %v sale %d: swap %s merges %s, scan %d merges %d",
									pool[0], pool[1], fee, ceiling, zeroForOne, yesIsToken0, s, swap.String(),
									merged.String(), wantSwap, wantMerged)
							}
						}
					}
				}
			}
		}
	}
	swap, merged := MergeSwap(math.I64(30), math.I64(7), math.I64(13), true, true, 9999, 0)
	if !swap.IsZero() || !merged.IsZero() {
		t.Fatalf("a 9999 bps fee merged %s with a swap of %s", merged.String(), swap.String())
	}
}

// TestMergeSwapMergesMoreThanTheRoot works through the cases that the
// truncated root of the merge quadratic (CalcSwapAmountForMerge) gets wrong on
// a pool of 1,200,000 token0 and 800,000 token1 where token0 is YES.
func TestMergeSwapMergesMoreThanTheRoot(t *testing.T) {
	r0, r1 := math.I64(1_200_000), math.I64(800_000)

	// Selling 1,000 token1 at a 75 bps fee: the root swaps 401 for 595, which
	// merges 595 and leaves 4 unsold. The fee rounds the swap input down, so
	// 403 is the best swap: its 598 cover the 597 unsold shares.
	root := CalcSwapAmountForMerge(math.I64(1_000), r1, r0, 75)
	eqUint(t, "root swap", root, 401)
	eqUint(t, "root output", feehook.AmountOutExactIn(root, r1, r0, 75), 595)
	swap, merged := MergeSwap(math.I64(1_000), r0, r1, false, true, 75, 1200)
	eqUint(t, "swap", swap, 403)
	eqUint(t, "merged", merged, 597)
	eqUint(t, "swap output", feehook.AmountOutExactIn(swap, r1, r0, 75), 598)

	// Selling 50,000 token0 at 30 bps: both swaps merge 19,665 pairs, and the
	// smaller one leaves the seller one more unsold share.
	eqUint(t, "plateau root", CalcSwapAmountForMerge(math.I64(50_000), r0, r1, 30), 30_333)
	swap, merged = MergeSwap(math.I64(50_000), r0, r1, true, true, 30, 1200)
	eqUint(t, "plateau swap", swap, 30_332)
	eqUint(t, "plateau merged", merged, 19_665)

	// Selling 600,000 token0 at 30 bps: the root swaps 400,327, a 1,273 bps
	// move that the 1,200 bps ceiling refuses, so the sale had no route. The
	// largest allowed swap is 371,727; 371,728 moves the price 1,201 bps. The
	// output is 188,772 from 371,725 on, so that swap merges as much.
	root = CalcSwapAmountForMerge(math.I64(600_000), r0, r1, 30)
	eqUint(t, "capped root", root, 400_327)
	if impact := saleImpact(400_327, 1_200_000, 800_000, true, true, 30); impact != 1273 {
		t.Fatalf("impact of the root swap: %d", impact)
	}
	if saleImpact(371_727, 1_200_000, 800_000, true, true, 30) != 1200 ||
		saleImpact(371_728, 1_200_000, 800_000, true, true, 30) != 1201 {
		t.Fatal("the ceiling does not fall between 371,727 and 371,728")
	}
	swap, merged = MergeSwap(math.I64(600_000), r0, r1, true, true, 30, 1200)
	eqUint(t, "capped swap", swap, 371_725)
	eqUint(t, "capped merged", merged, 188_772)
	eqUint(t, "output one share lower", feehook.AmountOutExactIn(math.I64(371_724), r0, r1, 30), 188_771)

	// At a 9000 bps fee the rounding moves the answer far above the root: on a
	// pool of 3 token0 and 100 token1, selling 11 token0, the root is 2, but a
	// swap below 10 keeps no input after the fee. The swap of 10 buys 25, of
	// which 1 merges with the 1 unsold share.
	eqUint(t, "high fee root", CalcSwapAmountForMerge(math.I64(11), math.I64(3), math.I64(100), 9000), 2)
	swap, merged = MergeSwap(math.I64(11), math.I64(3), math.I64(100), true, true, 9000, 0)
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
	swap, merged := MergeSwap(huge, r0, r1, true, true, 30, 1200)
	eqUint(t, "capped swap", swap, 371_725)
	eqUint(t, "capped merged", merged, 188_772)
	swap, merged = MergeSwap(huge, r0, r1, true, true, 30, 0)
	eqUint(t, "uncapped swap", swap, 962_887_462_388)
	eqUint(t, "uncapped merged", merged, 799_999)
}

// TestMergeSwapRefusesSalesAboveTheInt64Range covers the bound of a plan: the
// largest int64 sale plans the swaps of a sale of 2^62, and one share more,
// or the largest uint256, has no route.
func TestMergeSwapRefusesSalesAboveTheInt64Range(t *testing.T) {
	r0, r1 := math.I64(1_200_000), math.I64(800_000)
	largest := math.I64(9_223_372_036_854_775_807)
	swap, merged := MergeSwap(largest, r0, r1, true, true, 30, 1200)
	eqUint(t, "capped swap", swap, 371_725)
	eqUint(t, "capped merged", merged, 188_772)
	swap, merged = MergeSwap(largest, r0, r1, true, true, 30, 0)
	eqUint(t, "uncapped swap", swap, 962_887_462_388)
	eqUint(t, "uncapped merged", merged, 799_999)
	for _, s := range []*uint256.Uint{math.Add(largest, uint256.One()), maxUint()} {
		for _, ceiling := range []int64{0, 1200} {
			swap, merged = MergeSwap(s, r0, r1, true, true, 30, ceiling)
			if !swap.IsZero() || !merged.IsZero() {
				t.Fatalf("a sale of %s plans a swap of %s merging %s", s.String(), swap.String(),
					merged.String())
			}
		}
	}
}
