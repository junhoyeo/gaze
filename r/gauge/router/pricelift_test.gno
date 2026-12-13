package router

import (
	"chain"
	"strconv"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
)

// The bounded price review's reproductions (zz_efg_spike_test.gno and
// zz_efg_stale_test.gno), converted to assert the fix of the amended
// VAULT-SPEC D7. The pool accumulated the reserve ratio, which has no bound, so
// a lift of YES to an extreme that lasted one block dominated the average over
// a window of 30 minutes. And the window lags a real move of the pool, so the
// vault sold far below the pool right after one. Each test runs the review's
// sequence unchanged.

// swapUnder sells total of one side into a market's pool in swaps whose price
// impact is at most 1150, under the pool's ceiling of 1200, as a MsgRun can,
// and returns what the pool paid.
var swapUnder = func(cur realm, who address, market string, sellYes bool, total *uint256.Uint) *uint256.Uint {
	poolId, yesIs0 := poolFor(market)
	zeroForOne := sellYes == yesIs0
	got := zero()
	left := total.Clone()
	for !left.IsZero() {
		chunk := left.Clone()
		for amm.PriceImpactOf(poolId, chunk, zeroForOne, nowUnix()) > 1150 {
			chunk = math.Div(chunk, math.I64(2))
		}
		got = math.Add(got, swapPool(cur, who, market, sellYes, chunk))
		left = math.Sub(left, chunk)
	}
	return got
}

// A lift of YES to 9900, 9990 or 9999 in the block before the first window
// qualifies, unwound in the next block where the attacker also rebalances,
// moved p to 5650, 8429 and 9709, and the NO provider received 174,000, 62,840
// and 11,640 of the 200,000 it receives without the lift. The lift now moves p
// by at most one block's share of the window, and the rebalance in the block of
// the unwind aborts, because that block opened at the lifted price. The next
// block opens at the pool's price after the unwind. After the lifts to 9908 and
// 9993 that price is within 200 basis points of p, the rebalance merges, and the
// NO provider loses at most one block's share of the merged pairs. The lift to
// 9999 left the pool at 5251, so the rebalance waits for p.
func TestReviewOneBlockLiftDoesNotMoveTheRebalance(cur realm, t *testing.T) {
	bound := oneBlockShare(MinTwapInterval)
	for _, c := range []struct {
		target int64
		merges bool // whether the block after the unwind opens within 200 of p
	}{{9900, true}, {9990, true}, {9999, false}} {
		resetRealm()
		suffix := strconv.FormatInt(c.target, 10)
		honest := reviewPair(cur, t, "Lift honest rebalance "+suffix)
		attacked := reviewPair(cur, t, "Lift attacked rebalance "+suffix)
		testing.SkipHeights(MinTwapInterval/5 - 1)
		splitFor(cur, mallory(), attacked, 400_000_000)
		_, yesOut := liftYes(cur, mallory(), attacked, c.target)
		lifted := yesSpot(attacked)
		testing.SkipHeights(1)
		swapUnder(cur, mallory(), attacked, true, yesOut)
		pA, pH := TwapPriceBps(attacked), TwapPriceBps(honest)
		testing.SetRealm(testing.NewUserRealm(mallory()))
		mustAbortWith(t, "rebalance in the block of the unwind", "lags the pool", func() {
			RebalanceBootstrapVault(cross(cur), attacked, uint256.Zero(), 0)
		})
		mergedH, _ := RebalanceBootstrapVault(cross(cur), honest, uint256.Zero(), 0)
		_, _, victimH := PositionOf(honest, victim())
		if pH != 5000 || pA-pH > bound {
			t.Fatalf("p %d after the lift, %d without; the bound is %d", pA, pH, bound)
		}
		eqUint(t, "NO provider's collateral without the lift", victimH, 200_000)

		testing.SkipHeights(1)
		unwound, pA := yesSpot(attacked), TwapPriceBps(attacked)
		testing.SetRealm(testing.NewUserRealm(mallory()))
		if !c.merges {
			mustAbortWith(t, "rebalance a block after the unwind", "lags the pool", func() {
				RebalanceBootstrapVault(cross(cur), attacked, uint256.Zero(), 0)
			})
			t.Logf("YES %d for one block, unwound to %d: p %d; the rebalance waits", lifted, unwound, pA)
			continue
		}
		mergedA, _ := RebalanceBootstrapVault(cross(cur), attacked, uint256.Zero(), 0)
		_, _, victimA := PositionOf(attacked, victim())
		t.Logf("YES %d for one block, unwound to %d: p %d, %d without; the NO provider received %s, %s without",
			lifted, unwound, pA, pH, victimA.String(), victimH.String())
		if pA-pH > bound || !mergedA.Eq(mergedH) {
			t.Fatalf("p %d after the lift, %d without; the bound is %d", pA, pH, bound)
		}
		if victimH.Gt(math.Add(victimA, math.MulDiv(mergedA, math.I64(bound), math.I64(math.BPS)))) {
			t.Fatalf("the lift cost the NO provider %s", math.Sub(victimH, victimA).String())
		}
	}
}

// The same lift, then a buy of the vault's NO in the block of the unwind. For
// 30,000 the vault sold the attacker 170,648 and 399,999 NO, where it sells
// 59,405 without the lift, and the second buy left the NO side its last share.
// The lift now lowers NO's p by at most one block's share of the window, and
// the vault does not sell below p.
func TestReviewOneBlockLiftDoesNotBuyTheVaultsNoCheaply(cur realm, t *testing.T) {
	bound := oneBlockShare(MinTwapInterval)
	for _, target := range []int64{9990, 9999} {
		resetRealm()
		suffix := strconv.FormatInt(target, 10)
		honest := bootstrap(cur, t, "Lift honest fill "+suffix, 1_000_000)
		attacked := bootstrap(cur, t, "Lift attacked fill "+suffix, 1_000_000)
		depositSide(cur, victim(), honest, false, 400_000)
		depositSide(cur, victim(), attacked, false, 400_000)
		testing.SkipHeights(MinTwapInterval/5 - 1)
		splitFor(cur, mallory(), attacked, 400_000_000)
		_, yesOut := liftYes(cur, mallory(), attacked, target)
		testing.SkipHeights(1)
		swapUnder(cur, mallory(), attacked, true, yesOut)
		pA, pH := TwapPriceBps(attacked), TwapPriceBps(honest)
		_, noA, _ := VaultState(attacked)
		_, noH, _ := VaultState(honest)
		pay(cur, mallory(), 30_000)
		Buy(cross(cur), attacked, false, 30_000, 0, mallory())
		testing.SetOriginSend(chain.NewCoins())
		pay(cur, bob(), 30_000)
		Buy(cross(cur), honest, false, 30_000, 0, bob())
		testing.SetOriginSend(chain.NewCoins())
		_, leftA, _ := VaultState(attacked)
		_, leftH, _ := VaultState(honest)
		soldA, soldH := math.Sub(noA, leftA), math.Sub(noH, leftH)
		most := sharesForCollateral(math.I64(30_000), buyPrice(math.BPS-pH-bound))
		t.Logf("YES lifted to %d: p %d, %d without; the vault sold %s NO for 30,000, %s without",
			target, pA, pH, soldA.String(), soldH.String())
		if pH != 5000 || pA-pH > bound || soldA.Gt(most) {
			t.Fatalf("the vault sold %s NO after the lift, at most %s at a NO price of %d",
				soldA.String(), most.String(), math.BPS-pH-bound)
		}
		eqUint(t, "NO sold without the lift", soldH, 59_405)
	}
}

// The same lift in the last blocks before the close, where the close window
// fee is 40 basis points, moved the settlement price to 8020, and the
// settlement merge and the budget split left the NO side 99,000 of the 250,000
// it gets without the lift. The window from the keeper's checkpoint to the
// close is 3000 seconds long, and the lift now moves p by at most one block's
// share of it.
func TestReviewOneBlockLiftBeforeTheCloseDoesNotMoveSettlement(cur realm, t *testing.T) {
	resetRealm()
	honest := bootstrapClosable(cur, t, "Lift honest settle", 1_000_000)
	attacked := bootstrapClosable(cur, t, "Lift attacked settle", 1_000_000)
	for _, market := range []string{honest, attacked} {
		depositSide(cur, mallory(), market, true, 400_000)
		depositSide(cur, victim(), market, false, 400_000)
		testing.SetRealm(testing.NewUserRealm(alice()))
		fundRouter(100_000)
		FundBudget(cross(cur), market, 100_000)
		testing.SetOriginSend(chain.NewCoins())
	}
	// A keeper records a checkpoint 3000 seconds before the close on both
	// markets, which is in [close - 2W, close - W].
	testing.SkipHeights((86400 - 3000) / 5)
	for _, market := range []string{honest, attacked} {
		testing.SetRealm(testing.NewUserRealm(bob()))
		UpdateTwap(cross(cur), market)
	}
	// The lift lasts the block ten seconds before the close, and the unwind
	// comes in the next block.
	testing.SkipHeights((3000 - 10) / 5)
	splitFor(cur, mallory(), attacked, 400_000_000)
	_, yesOut := liftYes(cur, mallory(), attacked, 9990)
	testing.SkipHeights(1)
	swapUnder(cur, mallory(), attacked, true, yesOut)
	testing.SkipHeights(1)
	if pamm.TradingOpen(attacked) {
		t.Fatalf("still open at %d, close %d", nowUnix(), pamm.GetMarket(attacked).Close)
	}
	pA, pH := TwapPriceBps(attacked), TwapPriceBps(honest)
	vA, vH := getVault(attacked), getVault(honest)
	_, mergedA := SettleRebalanceBudget(cross(cur), attacked)
	_, mergedH := SettleRebalanceBudget(cross(cur), honest)
	bound := oneBlockShare(3000)
	t.Logf("settlement p %d, %d without; NO side %s, %s without",
		pA, pH, vA.no.collateral.String(), vH.no.collateral.String())
	if pH != 5000 || pA-pH > bound || !mergedA.Eq(mergedH) {
		t.Fatalf("settlement p %d after the lift, %d without; the bound is %d", pA, pH, bound)
	}
	eqUint(t, "NO side without the lift", vH.no.collateral, 250_000)
	paid := math.Add(mergedA, math.I64(100_000))
	if vH.no.collateral.Gt(math.Add(vA.no.collateral, math.MulDiv(paid, math.I64(bound), math.I64(math.BPS)))) {
		t.Fatalf("the lift cost the NO side %s", math.Sub(vH.no.collateral, vA.no.collateral).String())
	}
}

// After a real move (Carol lifts YES to 8028 and keeps it), the vault sold YES
// at a window price that still held the old price, for up to 2W: five seconds
// after the move, at p 5021, it sold 39,439 YES for 20,000, worth 31,661 at the
// spot price, and 15 minutes after it, at p 6697, 29,351 YES worth 23,562. The
// vault now sells at the spot price plus the spread while the window lags.
func TestReviewVaultSellsAtTheSpotAfterARealMove(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Spot after a real move", 1_000_000)
	depositSide(cur, victim(), market, true, 300_000)
	warmUp()
	testing.SetRealm(testing.NewUserRealm(bob()))
	UpdateTwap(cross(cur), market)
	splitFor(cur, carol(), market, 3_000_000)
	liftYes(cur, carol(), market, 8000)
	for _, blocks := range []int64{1, 180, 180} {
		testing.SkipHeights(blocks)
		spot, p := yesSpot(market), TwapPriceBps(market)
		yesD, _, _ := VaultState(market)
		pay(cur, mallory(), 20_000)
		Buy(cross(cur), market, true, 20_000, 0, mallory())
		testing.SetOriginSend(chain.NewCoins())
		yesLeft, _, _ := VaultState(market)
		sold := math.Sub(yesD, yesLeft)
		t.Logf("spot %d, p %d: the vault sold %s YES for 20,000, worth %d at the spot price",
			spot, p, sold.String(), math.ToInt64(sold)*spot/math.BPS)
		if p > spot {
			t.Fatalf("p %d above the spot price %d after a lift", p, spot)
		}
		eqUint(t, "YES sold at the spot price", sold,
			math.ToInt64(sharesForCollateral(math.I64(20_000), buyPrice(spot))))
	}
}
