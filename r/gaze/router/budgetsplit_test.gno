package router

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// poolYesBps returns the YES probability of a market's pool at its reserves,
// in basis points rounded down.
func poolYesBps(market string) int64 {
	poolId, yesIs0 := poolFor(market)
	r0, r1 := amm.Reserves(poolId)
	if yesIs0 {
		return feehook.ProbabilityBps(r0, r1)
	}
	return feehook.ProbabilityBps(r1, r0)
}

// skewPool buys YES through the pool, which moves the pool's YES price above
// even odds, and returns the new price.
var skewPool = func(cur realm, t *testing.T, market string) int64 {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(80_000)
	if _, source := Buy(cross(cur), market, true, 80_000, 0, alice()); source != "amm" {
		t.Fatalf("source: %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	p := poolYesBps(market)
	if p < 5300 {
		t.Fatalf("pool not skewed: %d", p)
	}
	return p
}

// passTime moves the chain forward by a multiple of five seconds, one block
// each. Like every SkipHeights, it clears the realm and the coins the test set.
func passTime(seconds int64) {
	testing.SkipHeights(seconds / 5)
}

// fundBudget has Alice fund the budget of a market that trades.
var fundBudget = func(cur realm, market string, amount int64) {
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(amount)
	FundBudget(cross(cur), market, amount)
	testing.SetOriginSend(chain.NewCoins())
}

// closeEarly has the resolver, Alice, end trading now.
var closeEarly = func(cur realm, market string) {
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
}

// shareSeconds returns shares held for seconds, in fine-unit seconds.
func shareSeconds(shares, seconds int64) *uint256.Uint {
	return math.Mul(math.Mul(math.I64(shares), sideFine()), math.I64(seconds))
}

// The split by hand (VAULT-SPEC D6.4): averages over the market's life, the
// lifetime price as the weight, the participation floor, a zero duration and
// the largest values the bounds of section 4 allow.
func TestSplitBudgetByHand(t *testing.T) {
	b := math.I64(700_000)
	// YES averages 10 shares and NO 90 at p = 6000:
	// 700,000 * 10 * 6000 / (10 * 6000 + 90 * 4000) = 100,000.
	yes, no := splitBudget(b, shareSeconds(10, 100), shareSeconds(90, 100), 100, 6000)
	eqUint(t, "YES pot", yes, 100_000)
	eqUint(t, "NO pot", no, 600_000)
	// 30 shares for a third of the life average 10 shares.
	yes, no = splitBudget(b, shareSeconds(30, 100), shareSeconds(90, 300), 300, 6000)
	eqUint(t, "YES pot of a late provider", yes, 100_000)
	eqUint(t, "NO pot beside a late provider", no, 600_000)
	// An average of 10^18 fine units qualifies; one fine unit less does not.
	floor := math.Mul(sideMinOwned(), math.I64(100))
	yes, no = splitBudget(b, floor, zero(), 100, 5000)
	eqUint(t, "sole side at the floor", yes, 700_000)
	eqUint(t, "side without supply", no, 0)
	yes, no = splitBudget(b, math.Sub(floor, uint256.One()), zero(), 100, 5000)
	if !yes.IsZero() || !no.IsZero() {
		t.Fatal("a side below the floor took the budget")
	}
	yes, no = splitBudget(b, zero(), shareSeconds(1, 100), 100, 5000)
	eqUint(t, "sole NO side", no, 700_000)
	// A market that closed at its bootstrap allocates nothing.
	yes, no = splitBudget(b, zero(), zero(), 0, 5000)
	if !yes.IsZero() || !no.IsZero() {
		t.Fatal("a zero duration allocated the budget")
	}
	// D * F below 2^183 for 2^63 - 1 seconds: the averages are taken first,
	// so the weights never multiply L.
	h := int64(1<<63 - 1)
	big := math.Mul(math.Mul(math.I64(h), sideFine()), math.I64(h))
	yes, no = splitBudget(b, big, big, h, 9999)
	eqUint(t, "YES pot at the largest values", yes, 699_930)
	eqUint(t, "NO pot at the largest values", no, 70)
}

// A deposit that owns less than 10^-18 share keeps its side's average owned
// inventory below the participation floor, so the side takes no pot
// (VAULT-SPEC D6.4).
func TestBudgetSkipsASideBelowTheParticipationFloor(t *testing.T) {
	v := newVaultSide()
	a, b, c := newSideStake(), newSideStake(), newSideStake()
	v.deposit(a, math.I64(1))
	v.deposit(b, math.I64(9_999_999_999))
	v.sale(math.I64(9_999_999_999), math.I64(1))
	v.withdraw(b, math.I64(1))
	// a holds 10^-10 share, and after a second round 10^-20 share.
	v.deposit(c, math.I64(9_999_999_999))
	v.sale(math.I64(9_999_999_999), math.I64(1))
	v.withdraw(c, math.I64(1))
	if v.deposits != 1 || !v.owned().Lt(sideMinOwned()) || v.compoundedFine(a).IsZero() {
		t.Fatalf("owned %s, deposit %s", v.owned().String(), v.compoundedFine(a).String())
	}
	v.advance(86_400)
	other := shareSeconds(1, 86_400)
	yes, no := splitBudget(math.I64(1_000), v.exposure(), other, 86_400, 5000)
	eqUint(t, "pot of the side below the floor", yes, 0)
	eqUint(t, "pot of the other side", no, 1_000)
	yes, no = splitBudget(math.I64(1_000), v.exposure(), zero(), 86_400, 5000)
	if !yes.IsZero() || !no.IsZero() {
		t.Fatal("a side below the floor took the budget")
	}
}

// The budget follows each side's owned inventory over the market's life: a
// provider who joins after a third of it counts for two thirds of its
// inventory, the price of the split is the pool's average since the bootstrap,
// and a sole provider on a side collects its whole pot (VAULT-SPEC D6.3, D6.4,
// D6.5).
func TestBudgetSplitFollowsLifetimeInventory(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Budget split by lifetime inventory", 1_000_000)
	start := nowUnix()
	// The pool moves in the bootstrap block and stays there, so its average
	// since the bootstrap is its price now.
	p := skewPool(cur, t, market)
	passTime(1_800)
	depositSide(cur, bob(), market, true, 10_000)
	depositSide(cur, carol(), market, false, 90_000)
	joined := nowUnix()
	fundBudget(cur, market, 100_000)
	passTime(3_600)
	closeEarly(cur, market)
	closed := nowUnix()
	if frozen, _, _, _, unallocated := IncentiveState(market); frozen || !unallocated.Eq(math.I64(100_000)) {
		t.Fatal("the budget froze before anything asked for it")
	}

	allocated, pairs := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "allocated", allocated, 100_000)
	eqUint(t, "pairs", pairs, 0)
	frozen, price, yesPot, noPot, unallocated := IncentiveState(market)
	if !frozen || price != p {
		t.Fatalf("frozen %v at %d bps, pool at %d", frozen, price, p)
	}
	h := closed - start
	yesA := math.Div(shareSeconds(10_000, closed-joined), math.I64(h))
	noA := math.Div(shareSeconds(90_000, closed-joined), math.I64(h))
	yesWeight, noWeight := math.Mul(yesA, math.I64(p)), math.Mul(noA, math.I64(math.BPS-p))
	want := math.MulDiv(math.I64(100_000), yesWeight, math.Add(yesWeight, noWeight))
	if !yesPot.Eq(want) || !math.Add(yesPot, noPot).Eq(math.I64(100_000)) || !unallocated.IsZero() {
		t.Fatalf("pots %s and %s, want %s for YES", yesPot.String(), noPot.String(), want.String())
	}
	yesL, noL := ExposureOf(market)
	if !yesL.Eq(shareSeconds(10_000, closed-joined)) || !noL.Eq(shareSeconds(90_000, closed-joined)) {
		t.Fatal("L is not the owned inventory times the seconds it held")
	}
	checkVaultBooks(t, market, "settlement")

	// Each side has one provider, whose score is all of L.
	for _, c := range []struct {
		who address
		pot *uint256.Uint
	}{{bob(), yesPot}, {carol(), noPot}} {
		testing.SetRealm(testing.NewUserRealm(c.who))
		ageDeposit(market, c.who)
		if paid := ClaimProceeds(cross(cur), market, c.who); !paid.Eq(c.pot) {
			t.Fatalf("paid %s of a pot of %s", paid.String(), c.pot.String())
		}
		checkVaultBooks(t, market, "claim")
	}
}

// The lifetime price is the pool's average from the bootstrap to the close: a
// move late in the market's life counts for the time it held, and an update of
// the pool after the close changes nothing (VAULT-SPEC D6.3).
func TestLifetimePriceAveragesFromTheBootstrap(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Lifetime price", 1_000_000)
	even := poolYesBps(market)
	passTime(3_600)
	late := skewPool(cur, t, market)
	passTime(1_800)
	closeEarly(cur, market)
	// The resolver's account holds the pool's liquidity and takes half of it
	// out after the close, which moves the reserves by rounding.
	passTime(600)
	poolId, _ := poolFor(market)
	lp := shares.BalanceOf(alice(), amm.LpId(poolId))
	if lp.IsZero() {
		t.Fatal("the resolver holds no pool liquidity")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	amm.RemoveLiquidity(cross(cur), alice(), poolId, math.ToInt64(math.Div(lp, math.I64(2))), 0, 0, alice())
	passTime(600)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SettleRebalanceBudget(cross(cur), market)
	_, price, _, _, _ := IncentiveState(market)
	want := (even*3_600 + late*1_800) / 5_400
	t.Logf("pool %d bps for 3,600 s and %d bps for 1,800 s: lifetime %d bps", even, late, price)
	if price < want-1 || price > want+1 {
		t.Fatalf("lifetime price %d, want %d", price, want)
	}
}

// A market whose pool was empty at the bootstrap has no price series from the
// bootstrap, so its budget splits at the neutral 5000, whatever the pool did
// later (VAULT-SPEC D6.3).
func TestLifetimePriceIsNeutralWithoutASeed(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Lifetime price without a seed", 0)
	passTime(600)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(1_000_000)
	ProvideLiquidity(cross(cur), market, 1_000_000, 0, 0, 0, 0, 0, alice(), 0)
	testing.SetOriginSend(chain.NewCoins())
	skewPool(cur, t, market)
	depositSide(cur, bob(), market, true, 1_000)
	depositSide(cur, carol(), market, false, 3_000)
	fundBudget(cur, market, 8_000)
	passTime(1_800)
	closeEarly(cur, market)
	allocated, _ := SettleRebalanceBudget(cross(cur), market)
	_, price, yesPot, noPot, _ := IncentiveState(market)
	if price != 5000 {
		t.Fatalf("lifetime price %d without a seed", price)
	}
	// Equal weights: YES averages a third of NO's inventory.
	eqUint(t, "allocated", allocated, 8_000)
	eqUint(t, "YES pot", yesPot, 2_000)
	eqUint(t, "NO pot", noPot, 6_000)
}

// A side that held no owned inventory takes no part of the budget: the other
// side takes all of it, or with neither the budget stays for the treasury
// (VAULT-SPEC D6.4).
func TestBudgetSkipsASideWithoutSupply(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	market := bootstrapClosable(cur, t, "Budget with one side", 1_000_000)
	depositSide(cur, erin(), market, false, 1_000)
	fundBudget(cur, market, 40_000)
	passTime(900)
	closeEarly(cur, market)
	allocated, _ := SettleRebalanceBudget(cross(cur), market)
	_, _, yesPot, noPot, _ := IncentiveState(market)
	eqUint(t, "allocated", allocated, 40_000)
	eqUint(t, "YES pot", yesPot, 0)
	eqUint(t, "NO pot", noPot, 40_000)
	if getVault(market).yes.participants != 0 || getVault(market).no.participants != 1 {
		t.Fatal("participants do not match the providers")
	}

	resetRealm()
	useTestTreasury()
	market = bootstrapClosable(cur, t, "Budget without supply", 1_000_000)
	fundBudget(cur, market, 40_000)
	passTime(900)
	closeEarly(cur, market)
	allocated, _ = SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "allocated without supply", allocated, 0)
	eqUint(t, "budget left for the treasury", BudgetOf(market), 40_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, true)
	before := coinBalanceOf(treasuryAddr())
	FinalizeMarket(cross(cur), market)
	if got := coinBalanceOf(treasuryAddr()) - before; got != 40_000 {
		t.Fatalf("treasury received %d", got)
	}
}

// The budget cannot grow after trading stops, so it is allocated once: a
// second settlement allocates nothing (VAULT-SPEC D6.1, D6.5).
func TestBudgetIsFundedOnlyWhileTheMarketTrades(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Budget after trading", 0)
	depositSide(cur, bob(), market, true, 10_000)
	fundBudget(cur, market, 50_000)
	passTime(600)
	closeEarly(cur, market)
	fundRouter(70_000)
	mustAbortWith(t, "budget after trading stops", "market closed", func() {
		FundBudget(cross(cur), market, 70_000)
	})
	testing.SetOriginSend(chain.NewCoins())

	distributed, _ := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "first settlement", distributed, 50_000)
	pot := getVault(market).yes.budgetRemaining()
	distributed, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "second settlement", distributed, 0)
	eqUint(t, "second merge", merged, 0)
	if !getVault(market).yes.budgetRemaining().Eq(pot) || !pot.Eq(math.I64(50_000)) {
		t.Fatal("the second settlement changed the side's pot")
	}
}

// Top-ups during trading add to one budget, and a deposit five seconds before
// the close earns five seconds of share-time: it cannot earn the time before it
// arrived (VAULT-SPEC D6.1, D6.2).
func TestBudgetTopUpsAndALastInstantDeposit(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Top-ups and a late deposit", 0)
	depositSide(cur, bob(), market, true, 1_000)
	fundBudget(cur, market, 3_000)
	passTime(600)
	fundBudget(cur, market, 2_000)
	eqUint(t, "budget after the top-up", BudgetOf(market), 5_000)
	passTime(595)
	depositSide(cur, carol(), market, true, 1_000)
	passTime(5)
	closeEarly(cur, market)
	carolScore, _ := ScoreOf(market, carol())
	if !carolScore.Eq(shareSeconds(1_000, 5)) {
		t.Fatalf("the late deposit earned %s", carolScore.String())
	}
	allocated, _ := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "allocated", allocated, 5_000)
	// Bob holds 1,200,000 of the 1,205,000 YES share-seconds.
	bobReward, _ := RewardOf(market, bob())
	carolReward, _ := RewardOf(market, carol())
	eqUint(t, "Bob's reward", bobReward, 4_979)
	eqUint(t, "Carol's reward", carolReward, 20)
	checkVaultBooks(t, market, "settlement")
}
