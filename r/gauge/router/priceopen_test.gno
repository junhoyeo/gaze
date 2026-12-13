package router

import (
	"chain"
	"strconv"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// The bounded price review's reproductions of the fill price after a real move
// and of the rebalance at the lagging window price (zz_h_residual_test.gno and
// zz_h_rebalancelag_test.gno), converted to assert the fix of VAULT-SPEC D7 as
// amended in 9032b2e. Vault fills floored the price at the spot of the moment,
// and the rebalance merged at p alone. Each test runs the review's sequence.
// The rebalance test also records the keeper's checkpoints on the attacked
// twin, which rebalances again once the window has caught up.

// pushYesTo sells YES from who's shares into a market's pool until the YES
// spot is at most target, in swaps under the price impact ceiling, and returns
// the YES sold and the NO received. It is the push of the review's residual
// reproduction.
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

// residualCase is one market of the residual reproduction: the pool seed, the
// victim's YES in the vault, the YES price of the real move, whether the attack
// waits 48 hours for the launch fee to decay, and the blocks between the move
// and the attack.
type residualCase struct {
	seed, vault, target int64
	late                bool
	lag                 int64
}

// residualRun lifts YES and keeps it, then in a later block pushes the spot to
// p, buys the vault's YES and swaps back, as the review did. It returns the
// fill price, the block-open price, the attacker's net at the final spot, and
// what the providers lost against the final spot plus the spread.
var residualRun = func(cur realm, t *testing.T, c residualCase) (int64, int64, int64, int64) {
	resetRealm()
	desc := "Residual " + strconv.FormatInt(c.seed, 10) + " " + strconv.FormatInt(c.vault, 10) + " " +
		strconv.FormatInt(c.target, 10) + " " + strconv.FormatInt(c.lag, 10)
	if c.late {
		desc += " late"
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(c.seed)
	market, _ := BootstrapMarket(cross(cur), desc, alice(), nowUnix()+30*86400, false, "30", c.seed, alice())
	testing.SetOriginSend(chain.NewCoins())
	depositSide(cur, victim(), market, true, c.vault)
	if c.late {
		testing.SkipHeights(172800 / 5)
		testing.SetRealm(testing.NewUserRealm(bob()))
		UpdateTwap(cross(cur), market)
	}
	warmUp()
	testing.SetRealm(testing.NewUserRealm(bob()))
	UpdateTwap(cross(cur), market)
	// The real move: Carol lifts YES and keeps it.
	splitFor(cur, carol(), market, 50*c.seed)
	liftYes(cur, carol(), market, c.target)
	testing.SkipHeights(c.lag)

	m := pamm.GetMarket(market)
	v := getVault(market)
	spot0, p := yesSpot(market), TwapPriceBps(market)
	// One block: push, buy, swap back.
	splitFor(cur, mallory(), market, 20*c.seed)
	yes0, no0 := shares.BalanceOf(mallory(), m.Id), shares.BalanceOf(mallory(), m.NoId)
	_, noGot := pushYesTo(cur, mallory(), market, p)
	low := yesSpot(market)
	price := buyPrice(salePrice(true, p, blockOpenBps(market)))
	collateral := collateralForShares(v.yes.forSale(), price)
	yesD, earned := v.yes.total.Clone(), v.yes.collateral.Clone()
	pay(cur, mallory(), math.ToInt64(collateral))
	Buy(cross(cur), market, true, math.ToInt64(collateral), 0, mallory())
	testing.SetOriginSend(chain.NewCoins())
	fromVault := math.Sub(yesD, v.yes.total)
	paid := math.Sub(v.yes.collateral, earned)
	swapUnder(cur, mallory(), market, false, noGot)
	s := yesSpot(market)
	yes1, no1 := shares.BalanceOf(mallory(), m.Id), shares.BalanceOf(mallory(), m.NoId)
	value := func(y *uint256.Uint) int64 { return math.ToInt64(y) * s / math.BPS }
	lpLoss := math.ToInt64(collateralForShares(fromVault, buyPrice(s))) - math.ToInt64(paid)
	net := value(yes1) - value(yes0) + (math.ToInt64(no1)-math.ToInt64(no0))*(math.BPS-s)/math.BPS -
		math.ToInt64(collateral)
	t.Logf("pool %d, vault %d YES, move to %d, %d blocks later, late=%v: spot %d, p %d; pushed to %d",
		c.seed, c.vault, c.target, c.lag, c.late, spot0, p, low)
	t.Logf("  the vault sold %s YES for %s at %d; spot back to %d; attacker net %d; YES providers lose %d",
		fromVault.String(), paid.String(), price, s, net, lpLoss)
	return price, spot0, net, lpLoss
}

// After a real move of YES, the window price p lags the spot. The caller sold
// YES into the pool until the spot was at p, bought the vault's YES at p plus
// the spread and bought its YES back, all in one block. In a 1,000,000 pool with
// 300,000 YES in the vault and a move to 8037, 48 hours after bootstrap, the
// round trip cost 1,736, the YES providers lost 94,320 against the spot plus
// the spread, and the caller netted 87,453. The fill now pays the block-open
// price plus the spread, which the push does not change: in every case of the
// review the caller loses and the providers lose nothing.
func TestReviewPushBackToPAfterARealMoveBuysAtTheBlockOpenPrice(cur realm, t *testing.T) {
	for _, c := range []residualCase{
		{seed: 1_000_000, vault: 300_000, target: 6500, late: false, lag: 1},
		{seed: 1_000_000, vault: 300_000, target: 8000, late: false, lag: 1},
		{seed: 1_000_000, vault: 30_000, target: 8000, late: false, lag: 1},
		{seed: 1_000_000, vault: 300_000, target: 6500, late: true, lag: 1},
		{seed: 1_000_000, vault: 300_000, target: 8000, late: true, lag: 1},
		{seed: 1_000_000, vault: 300_000, target: 8000, late: true, lag: 180},
		{seed: 10_000_000, vault: 300_000, target: 8000, late: true, lag: 1},
		{seed: 10_000_000, vault: 3_000_000, target: 8000, late: true, lag: 1},
		{seed: 1_000_000, vault: 300_000, target: 5500, late: true, lag: 1},
	} {
		price, open, net, lpLoss := residualRun(cur, t, c)
		if price != buyPrice(open) || net >= 0 || lpLoss > 0 {
			t.Fatalf("fill price %d with block-open %d; attacker net %d, providers' loss %d", price, open, net,
				lpLoss)
		}
	}
}

// After a real move of YES, p lags the spot for up to 2W, and anyone may
// deposit and rebalance. In twin markets the victim has 300,000 YES in each
// vault and Carol lifts YES to 8028 on both. Five seconds later Mallory minted
// 300,000 pairs on the attacked twin, deposited the NO, kept the YES and
// rebalanced at p 5008: the victim's YES earned 150,238 where the same rebalance
// 2W later, at p 8028, pays 240,838. The rebalance now aborts while p is more
// than 200 basis points from the block-open price. Once the window has caught up
// it merges on both twins, and the victim earns the same on both.
func TestReviewRebalanceWaitsForTheWindowAfterARealMove(cur realm, t *testing.T) {
	resetRealm()
	honest := bootstrap(cur, t, "Rebalance lag honest", 1_000_000)
	attacked := bootstrap(cur, t, "Rebalance lag attacked", 1_000_000)
	for _, market := range []string{honest, attacked} {
		depositSide(cur, victim(), market, true, 300_000)
	}
	warmUp()
	for _, market := range []string{honest, attacked} {
		testing.SetRealm(testing.NewUserRealm(bob()))
		UpdateTwap(cross(cur), market)
		splitFor(cur, carol(), market, 50_000_000)
		liftYes(cur, carol(), market, 8000)
	}
	testing.SkipHeights(1)
	spotA, pA := yesSpot(attacked), TwapPriceBps(attacked)
	depositSide(cur, mallory(), attacked, false, 300_000)
	testing.SetRealm(testing.NewUserRealm(mallory()))
	mustAbortWith(t, "rebalance five seconds after the move", "lags the pool", func() {
		RebalanceBootstrapVault(cross(cur), attacked, uint256.Zero(), 0)
	})

	// A keeper records a checkpoint on both twins every quarter window, and
	// after 2W Mallory deposits NO on the honest twin too and rebalances both.
	for i := 0; i < 24; i++ {
		testing.SkipHeights(MinTwapInterval / 5 / 4)
		for _, market := range []string{honest, attacked} {
			testing.SetRealm(testing.NewUserRealm(bob()))
			UpdateTwap(cross(cur), market)
		}
	}
	depositSide(cur, mallory(), honest, false, 300_000)
	spotH, pH := yesSpot(honest), TwapPriceBps(honest)
	testing.SetRealm(testing.NewUserRealm(mallory()))
	mergedH, yesH := RebalanceBootstrapVault(cross(cur), honest, uint256.Zero(), 0)
	mergedA, yesA := RebalanceBootstrapVault(cross(cur), attacked, uint256.Zero(), 0)
	_, _, victimH := PositionOf(honest, victim())
	_, _, victimA := PositionOf(attacked, victim())
	t.Logf("5 s after the move: spot %d, p %d, the rebalance aborts; 2W after it: spot %d, p %d", spotA, pA,
		spotH, pH)
	t.Logf("merged %s and %s pairs, YES side %s and %s; the victim earned %s and %s",
		mergedH.String(), mergedA.String(), yesH.String(), yesA.String(), victimH.String(), victimA.String())
	if spotA != 8028 || pA != 5008 || pH != spotH || !mergedA.Eq(mergedH) || !yesA.Eq(yesH) {
		t.Fatal("the twins did not merge alike once the window caught up")
	}
	eqUint(t, "victim's collateral", victimA, 240_838)
	eqUint(t, "victim's collateral on the honest twin", victimH, 240_838)
}
