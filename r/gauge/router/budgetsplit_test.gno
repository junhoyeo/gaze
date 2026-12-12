package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/pamm"
)

// skewTwap buys YES through the pool and takes two idle observations, so the
// TWAP is a YES price above even odds.
var skewTwap = func(cur realm, t *testing.T, market string) int64 {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(80_000)
	if _, source := Buy(cross(cur), market, true, math.I64(80_000), zero(), alice()); source != "amm" {
		t.Fatalf("source: %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(100)
	UpdateTwap(cross(cur), market)
	testing.SkipHeights(400)
	UpdateTwap(cross(cur), market)
	p := ClampPrice(TwapPriceBps(market))
	if p < 5300 {
		t.Fatalf("TWAP not skewed: %d", p)
	}
	return p
}

// The budget is split by each side's owned inventory value, measured before
// the settlement merge; with no ownerless inventory that is D times the price
// (VAULT-SPEC D6, section 7 item 11).
func TestBudgetSplitFollowsInventoryValueBeforeTheMerge(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Budget split by value", 1_000_000)
	p := skewTwap(cur, t, market)
	depositSide(cur, bob(), market, true, 10_000)
	depositSide(cur, carol(), market, false, 90_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100_000)
	FundBudget(cross(cur), market, math.I64(100_000))
	testing.SetOriginSend(chain.NewCoins())
	pamm.CloseMarket(cross(cur), market)

	_, _, bobBefore := PositionOf(market, bob())
	_, _, carolBefore := PositionOf(market, carol())
	distributed, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "pairs merged", merged, 9_999)
	eqUint(t, "distributed", distributed, 109_999)
	_, _, bobAfter := PositionOf(market, bob())
	_, _, carolAfter := PositionOf(market, carol())

	yesValue, noValue := 10_000*p, 90_000*(math.BPS-p)
	yesBudget := math.ToInt64(math.MulDiv(math.I64(100_000), math.I64(yesValue), math.I64(yesValue+noValue)))
	yesMerge := 9_999 * p / math.BPS
	if yesBudget > 15_000 {
		t.Fatalf("a side with a tenth of the inventory got %d of the budget", yesBudget)
	}
	near(t, "YES side's collateral", math.ToInt64(math.Sub(bobAfter, bobBefore)), yesMerge+yesBudget, 1)
	near(t, "NO side's collateral", math.ToInt64(math.Sub(carolAfter, carolBefore)),
		9_999-yesMerge+100_000-yesBudget, 1)
	checkVaultBooks(t, market, "settlement")
}

// Settlement sends no budget to a side that cannot take gains: one that holds
// only unowned dust, or one whose deposits compounded to nothing (VAULT-SPEC
// D6, section 7 item 12).
func TestSettlementSkipsASideThatCannotTakeGains(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Budget skips dust side", 0)
	// The NO side sells all but one share and its providers leave: NO holds dust.
	depositSide(cur, bob(), market, false, 100_000)
	depositSide(cur, dave(), market, false, 33_333)
	_, d, _ := VaultState(market)
	buyFromVault(cur, market, false, math.Sub(d, math.I64(1)))
	exitSide(cur, market, bob(), false)
	exitSide(cur, market, dave(), false)
	depositSide(cur, carol(), market, true, 50_000)
	_, dust, _ := VaultState(market)
	if dust.IsZero() || getVault(market).no.deposits != 0 {
		t.Fatal("the NO side should hold only dust")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(40_000)
	FundBudget(cross(cur), market, math.I64(40_000))
	testing.SetOriginSend(chain.NewCoins())
	pamm.CloseMarket(cross(cur), market)
	noCollateral := getVault(market).no.collateral.Clone()
	_, _, before := PositionOf(market, carol())
	SettleRebalanceBudget(cross(cur), market)
	_, _, after := PositionOf(market, carol())
	near(t, "YES side's budget", math.ToInt64(math.Sub(after, before)), 40_000, 1)
	if !getVault(market).no.collateral.Eq(noCollateral) {
		t.Fatal("the dust side received budget")
	}
	checkVaultBooks(t, market, "settlement")

	// A side whose deposit remains while it owns nothing takes no gains either.
	v := getVault(market)
	v.no.deposits = 1
	v.no.total = zero()
	v.no.unowned = zero()
	before = v.yes.collateral.Clone()
	distributeBudget(market, math.I64(1_000), math.I64(1), zero())
	if !math.Sub(v.yes.collateral, before).Eq(math.I64(1_000)) {
		t.Fatal("the YES side did not take the whole budget")
	}
}

// One YES share remains, half owned by a depositor. Only that half counts
// toward the side's share of the settlement budget.
func TestBudgetSplitExcludesAbandonedFractions(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Budget with fractional ownership", 0)
	depositSide(cur, bob(), market, true, 30_000)
	depositSide(cur, carol(), market, true, 30_000)
	buyFromVault(cur, market, true, math.I64(59_999))
	exitSide(cur, market, bob(), true)
	depositSide(cur, dave(), market, false, 10)
	v := getVault(market)
	eqUint(t, "YES inventory", v.yes.total, 1)
	// Bob leaves half a share, less the rounding of P in one sale: at most
	// 10^-27 of half a share, plus one fine unit (VAULT-SPEC 3.8).
	half := dec("500000000000000000000000000000000000")
	if v.yes.unowned.Gt(half) || math.Sub(half, v.yes.unowned).Gt(math.I64(500_000_001)) {
		t.Fatalf("ownerless YES fine units: %s", v.yes.unowned.String())
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100_000)
	FundBudget(cross(cur), market, math.I64(100_000))
	testing.SetOriginSend(chain.NewCoins())
	pamm.CloseMarket(cross(cur), market)
	p := ClampPrice(TwapPriceBps(market))
	// Weights in half shares: one YES half versus two halves per NO share.
	yesBudget := int64(100_000)*p / (p+2*math.ToInt64(v.no.total)*(math.BPS-p))
	before := v.yes.collateral.Clone()
	_, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "pairs merged", merged, 0)
	near(t, "YES budget", math.ToInt64(math.Sub(v.yes.collateral, before)), yesBudget, 1)
}


// A side whose deposits own less than 10^-18 share takes no part of the
// budget: its part goes to the other side, or stays for the treasury when
// neither side takes part (VAULT-SPEC D6, section 7 item 18).
func TestBudgetSkipsASideBelowTheParticipationFloor(cur realm, t *testing.T) {
	resetRealm()
	// bob keeps 10^-20 of the last YES share after two rounds in which a
	// provider fills the side and every share but one sells.
	belowFloor := func(desc string) string {
		market := bootstrapClosable(cur, t, desc, 0)
		depositSide(cur, bob(), market, true, 1)
		for _, who := range []address{carol(), dave()} {
			depositSide(cur, who, market, true, 9_999_999_999)
			buyFromVault(cur, market, true, math.I64(9_999_999_999))
			exitSide(cur, market, who, true)
		}
		// The fills leave alice a NO deposit; she withdraws it.
		if HasNoDeposit(market, alice()) {
			exitSide(cur, market, alice(), false)
		}
		yes := getVault(market).yes
		if yes.deposits != 1 || !yes.owned().Lt(sideMinOwned()) {
			t.Fatalf("YES owned %s, %d deposits", yes.owned().String(), yes.deposits)
		}
		testing.SetRealm(testing.NewUserRealm(alice()))
		fundRouter(100_000)
		FundBudget(cross(cur), market, math.I64(100_000))
		testing.SetOriginSend(chain.NewCoins())
		return market
	}

	market := belowFloor("Budget floor, one side")
	depositSide(cur, erin(), market, false, 1_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	v := getVault(market)
	yesCollateral := v.yes.collateral.Clone()
	_, _, before := PositionOf(market, erin())
	distributed, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "pairs merged", merged, 0)
	eqUint(t, "distributed", distributed, 100_000)
	_, _, after := PositionOf(market, erin())
	near(t, "NO side's budget", math.ToInt64(math.Sub(after, before)), 100_000, 1)
	if !v.yes.collateral.Eq(yesCollateral) {
		t.Fatal("the YES side below the floor received budget")
	}
	checkVaultBooks(t, market, "settlement")

	market = belowFloor("Budget floor, no side")
	pamm.CloseMarket(cross(cur), market)
	distributed, _ = SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "distributed", distributed, 0)
	v = getVault(market)
	if v.no.deposits != 0 {
		t.Fatal("the NO side has a deposit")
	}
	eqUint(t, "budget left for the treasury", v.Budget, 100_000)
}


// The budget cannot grow after trading stops, so settlement distributes it
// once: a second settlement distributes nothing (VAULT-SPEC 6.3, section 7
// item 19).
func TestBudgetIsFundedOnlyWhileTheMarketTrades(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Budget after trading", 0)
	depositSide(cur, bob(), market, true, 10_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50_000)
	FundBudget(cross(cur), market, math.I64(50_000))
	testing.SetOriginSend(chain.NewCoins())
	pamm.CloseMarket(cross(cur), market)
	fundRouter(70_000)
	mustAbortWith(t, "budget after trading stops", "market closed", func() {
		FundBudget(cross(cur), market, math.I64(70_000))
	})
	testing.SetOriginSend(chain.NewCoins())

	distributed, _ := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "first settlement", distributed, 50_000)
	collateral := getVault(market).yes.collateral.Clone()
	distributed, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "second settlement", distributed, 0)
	eqUint(t, "second merge", merged, 0)
	if !getVault(market).yes.collateral.Eq(collateral) {
		t.Fatal("the second settlement changed the side's collateral")
	}
}
