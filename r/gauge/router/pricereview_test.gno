package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// The router review's reproductions of the price manipulation that VAULT-SPEC
// D7 fixes, converted to assert the fix. The vault read the pool's spot price
// until the first UpdateTwap, nothing in the router called UpdateTwap, and the
// first UpdateTwap cached the spot price for MinTwapInterval. A caller moved
// the pool, called the vault and swapped back in one transaction.

func victim() address {
	return testutils.TestAddress("victim")
}

// reviewPair bootstraps a seeded market where the victim deposits 400,000 NO
// and the attacker 400,000 YES into the vault, each keeping the other side.
var reviewPair = func(cur realm, t *testing.T, desc string) string {
	market := bootstrap(cur, t, desc, 1_000_000)
	depositSide(cur, victim(), market, false, 400_000)
	depositSide(cur, mallory(), market, true, 400_000)
	return market
}

// The rebalance split the merged collateral at the spot price, so the YES
// provider lifted YES with its own NO, rebalanced and swapped back, and the NO
// provider received 135,400 instead of 200,000. The rebalance now aborts until
// the market has a price window, and then the attack splits at the window
// price.
func TestReviewLiftedSpotDoesNotMoveTheRebalanceSplit(cur realm, t *testing.T) {
	resetRealm()
	honest := reviewPair(cur, t, "Review honest rebalance")
	attacked := reviewPair(cur, t, "Review attacked rebalance")
	testing.SetRealm(testing.NewUserRealm(mallory()))
	mustAbortWith(t, "rebalance right after bootstrap", "no price", func() {
		RebalanceBootstrapVault(cross(cur), honest, uint256.Zero(), 0)
	})
	warmUp()
	testing.SetRealm(testing.NewUserRealm(mallory()))
	mergedH, yesH := RebalanceBootstrapVault(cross(cur), honest, uint256.Zero(), 0)

	noId := pamm.GetMarket(attacked).NoId
	noBefore := shares.BalanceOf(mallory(), noId)
	yesGot := swapChunks(cur, mallory(), attacked, false, math.I64(400_000))
	lifted := yesSpot(attacked)
	testing.SetRealm(testing.NewUserRealm(mallory()))
	mergedA, yesA := RebalanceBootstrapVault(cross(cur), attacked, uint256.Zero(), 0)
	swapChunks(cur, mallory(), attacked, true, yesGot)
	noCost := math.Sub(noBefore, shares.BalanceOf(mallory(), noId))

	_, _, victimH := PositionOf(honest, victim())
	_, _, victimA := PositionOf(attacked, victim())
	_, _, malloryH := PositionOf(honest, mallory())
	_, _, malloryA := PositionOf(attacked, mallory())
	t.Logf("spot lifted to %d; YES side %s, %s without the lift; the round trip cost %s NO",
		lifted, yesA.String(), yesH.String(), noCost.String())
	if lifted < 6000 || !mergedA.Eq(mergedH) || !yesA.Eq(yesH) || !malloryA.Eq(malloryH) {
		t.Fatal("the lift moved the rebalance split")
	}
	eqUint(t, "NO provider's collateral, no lift", victimH, 200_000)
	eqUint(t, "NO provider's collateral, lift", victimA, 200_000)
	if noCost.IsZero() {
		t.Fatal("the round trip cost the attacker nothing")
	}
}

// The first UpdateTwap cached the spot price, so a lift, an UpdateTwap and a
// swap back left the router quoting the lifted price 25 minutes later. A
// checkpoint now holds the accumulator: 25 minutes after bootstrap the market
// has no price yet, and when it has one, the lift counts for the no time it
// lasted.
func TestReviewCheckpointAfterALiftCachesNothing(cur realm, t *testing.T) {
	resetRealm()
	market := reviewPair(cur, t, "Review cached twap")
	yesGot := swapChunks(cur, mallory(), market, false, math.I64(400_000))
	lifted := yesSpot(market)
	testing.SetRealm(testing.NewUserRealm(mallory()))
	UpdateTwap(cross(cur), market)
	swapChunks(cur, mallory(), market, true, yesGot)
	restored := yesSpot(market)
	testing.SkipHeights(300) // 25 minutes later, in another block
	if p := TwapPriceBps(market); p != 0 {
		t.Fatalf("price %d 25 minutes after bootstrap (lifted spot %d)", p, lifted)
	}
	testing.SetRealm(testing.NewUserRealm(victim()))
	mustAbortWith(t, "rebalance 25 minutes later", "no price", func() {
		RebalanceBootstrapVault(cross(cur), market, uint256.Zero(), 0)
	})
	testing.SkipHeights(60) // MinTwapInterval after the bootstrap checkpoint
	p := TwapPriceBps(market)
	t.Logf("lifted spot %d, restored spot %d, price after the window %d", lifted, restored, p)
	if lifted < 6000 || p != restored {
		t.Fatalf("price %d, restored spot %d", p, restored)
	}
	testing.SetRealm(testing.NewUserRealm(victim()))
	_, yesValue := RebalanceBootstrapVault(cross(cur), market, uint256.Zero(), 0)
	eqUint(t, "YES side's part", yesValue, 399_999*p/math.BPS)
}

// The vault filled a buyer at the spot price, so depressing YES before a buy
// and restoring it afterwards bought the YES providers' inventory cheaply, for
// a profit of 39,846. The vault now sells nothing right after bootstrap, and
// after the warm up the attack buys at the price of an honest buy.
func TestReviewDepressedSpotBuysNothingCheaply(cur realm, t *testing.T) {
	resetRealm()
	honest := bootstrap(cur, t, "Review honest vault buy", 1_000_000)
	attacked := bootstrap(cur, t, "Review attacked vault buy", 1_000_000)
	depositSide(cur, victim(), honest, true, 300_000)
	depositSide(cur, victim(), attacked, true, 300_000)
	if quote := QuoteBootstrapBuy(attacked, true, math.I64(50_500)); !quote.VaultShares.IsZero() {
		t.Fatalf("the vault quoted %s YES right after bootstrap", quote.VaultShares.String())
	}
	warmUp()

	// 50,500 buys exactly 100,000 YES at 5000 plus the spread.
	pay(cur, mallory(), 50_500)
	outH, sourceH := Buy(cross(cur), honest, true, 50_500, 0, mallory())
	testing.SetOriginSend(chain.NewCoins())

	// The attacker splits 400,000, dumps the YES into the pool, buys from the
	// vault, and buys the YES back with the NO the pool paid.
	m := pamm.GetMarket(attacked)
	splitFor(cur, mallory(), attacked, 400_000)
	noGot := swapChunks(cur, mallory(), attacked, true, math.I64(400_000))
	depressed := yesSpot(attacked)
	pay(cur, mallory(), 50_500)
	outA, sourceA := Buy(cross(cur), attacked, true, 50_500, 0, mallory())
	testing.SetOriginSend(chain.NewCoins())
	swapChunks(cur, mallory(), attacked, false, noGot)
	restored := yesSpot(attacked)

	yes := shares.BalanceOf(mallory(), m.Id)
	no := shares.BalanceOf(mallory(), m.NoId)
	// Pairs count at par, the rest at the restored spot price. The attacker
	// paid 450,500 in total.
	pairs := math.Min(yes, no)
	value := math.ToInt64(pairs) + math.ToInt64(math.Sub(yes, pairs))*restored/math.BPS +
		math.ToInt64(math.Sub(no, pairs))*(math.BPS-restored)/math.BPS
	honestValue := math.ToInt64(outH) * 5000 / math.BPS
	t.Logf("spot depressed to %d; %s YES from %s, %s from %s without the dump; profit %d, %d without",
		depressed, outA.String(), sourceA, outH.String(), sourceH, value-450_500, honestValue-50_500)
	if depressed > 4000 || sourceA != "otc" || sourceH != "otc" || !outA.Eq(outH) {
		t.Fatal("the dump changed the vault fill")
	}
	if value-450_500 > honestValue-50_500 {
		t.Fatal("the manipulation paid")
	}
}

// The window of the old price ran from the last UpdateTwap, which nothing
// called, so a day later a real move of the pool barely moved it and the vault
// kept selling at the old price. The window now spans at most 2 *
// MinTwapInterval: the vault sells nothing until a checkpoint is
// MinTwapInterval old, and then at the price since the move.
func TestReviewVaultDoesNotSellAtAStalePrice(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(1_000_000)
	market, _ := BootstrapMarket(cross(cur), "Review stale twap", alice(), nowUnix()+30*86400, false, "30",
		1_000_000, alice())
	testing.SetOriginSend(chain.NewCoins())
	depositSide(cur, victim(), market, true, 300_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	UpdateTwap(cross(cur), market)
	testing.SkipHeights(17_280) // one day, no checkpoint
	// The market moves: Carol sells 400,000 NO into the pool.
	splitFor(cur, carol(), market, 400_000)
	swapChunks(cur, carol(), market, false, math.I64(400_000))
	testing.SkipHeights(120) // ten minutes later
	if p := TwapPriceBps(market); p != 0 {
		t.Fatalf("price %d a day after the last checkpoint", p)
	}
	yesBefore, _, _ := VaultState(market)
	pay(cur, mallory(), 100_000)
	_, source := Buy(cross(cur), market, true, 100_000, 0, mallory())
	testing.SetOriginSend(chain.NewCoins())
	if yesAfter, _, _ := VaultState(market); source == "otc" || source == "mult" || !yesAfter.Eq(yesBefore) {
		t.Fatalf("the vault sold without a price window (source %s)", source)
	}

	// The buy recorded a checkpoint. Once it is MinTwapInterval old, the price
	// is the pool's price since the buy, and a vault fill pays at least its
	// value at that price.
	testing.SkipHeights(MinTwapInterval / 5)
	spot := yesSpot(market)
	p := TwapPriceBps(market)
	pay(cur, mallory(), 100_000)
	out, source := Buy(cross(cur), market, true, 100_000, 0, mallory())
	testing.SetOriginSend(chain.NewCoins())
	valueAtSpot := math.ToInt64(out) * spot / math.BPS
	t.Logf("spot %d, price %d; the vault sold %s YES (%s) for 100000, worth %d at the spot price",
		spot, p, out.String(), source, valueAtSpot)
	if p != spot || (source != "otc" && source != "mult") || valueAtSpot > 100_000 {
		t.Fatalf("price %d, spot %d, value %d from %s", p, spot, valueAtSpot, source)
	}
}
