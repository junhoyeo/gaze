package router

import (
	"chain"
	"chain/banker"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// coinBalanceOf returns the collateral balance of an account.
func coinBalanceOf(who address) int64 {
	return banker.NewReadonlyBanker().GetCoin(who, Denom)
}

// bootstrapClosable creates a market whose resolver may close it early, which is
// what the settlement paths need.
var bootstrapClosable = func(cur realm, t *testing.T, desc string, seed int64) string {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(seed)
	marketId, _ := BootstrapMarket(cross(cur), desc, alice(), nowUnix()+86400, true, "30",
		seed, alice())
	if !IsBootstrapped(marketId) {
		t.Fatal("market not bootstrapped")
	}
	return marketId
}

// pricedClosable is pricedMarket for a market that its resolver may close: it
// is seeded with pricedSeed and warmed up, so its vault can sell once the
// pool's window covers the side's shares for sale.
var pricedClosable = func(cur realm, t *testing.T, desc string) string {
	t.Helper()
	market := bootstrapClosable(cur, t, desc, pricedSeed)
	warmUp()
	return market
}

// Settlement freezes the budget of a market that stopped trading and moves no
// shares: it returns the budget allocated to the vault sides and zero pairs. A
// provider on both sides collects both pots in one claim (VAULT-SPEC D2, D6).
func TestSettleRebalanceBudget(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrapClosable(cur, t, "Settle budget market", 0)
	depositSide(cur, bob(), marketId, true, 50_000)
	depositSide(cur, bob(), marketId, false, 100_000)
	fundBudget(cur, marketId, 50_000)
	if BudgetOf(marketId).String() != "50000" {
		t.Fatalf("budget: %s", BudgetOf(marketId).String())
	}
	passTime(3_600)
	closeEarly(cur, marketId)
	yesBefore, noBefore, _ := VaultState(marketId)

	distributed, merged := SettleRebalanceBudget(cross(cur), marketId)
	eqUint(t, "pairs merged", merged, 0)
	eqUint(t, "distributed", distributed, 50_000)
	yesAfter, noAfter, budget := VaultState(marketId)
	if !yesAfter.Eq(yesBefore) || !noAfter.Eq(noBefore) || !budget.IsZero() {
		t.Fatal("settlement moved shares or left budget")
	}
	// No pool, so the split is at 5000: YES averages a third of the inventory.
	_, price, yesPot, noPot, _ := IncentiveState(marketId)
	if price != 5000 || !yesPot.Eq(math.I64(16_666)) || !noPot.Eq(math.I64(33_334)) {
		t.Fatalf("price %d, pots %s and %s", price, yesPot.String(), noPot.String())
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	yesOut, _ := WithdrawFromVault(cross(cur), marketId, true, 50_000, bob())
	eqUint(t, "YES withdrawn", yesOut, 50_000)
	claimed := ClaimProceeds(cross(cur), marketId, bob())
	eqUint(t, "both pots in one claim", claimed, 50_000)
	v := getVault(marketId)
	if v.yes.participants != 0 || v.no.participants != 0 || !v.yes.budgetRemaining().IsZero() ||
		!v.no.budgetRemaining().IsZero() || !invariantOk(marketId) {
		t.Fatal("the claim did not account for both sides")
	}
	// The NO deposit keeps its shares and has nothing more to collect.
	noOut, earned := WithdrawFromVault(cross(cur), marketId, false, 100_000, bob())
	eqUint(t, "NO withdrawn", noOut, 100_000)
	eqUint(t, "earned at the NO withdrawal", earned, 0)
	checkVaultBooks(t, marketId, "after both exits")
}

// TestSettleRequiresAClosedMarket covers the timing guard.
func TestSettleRequiresAClosedMarket(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrapClosable(cur, t, "Settle timing market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "settle an open market", func() {
		SettleRebalanceBudget(cross(cur), marketId)
	})
}

// TestSettleWithoutProvidersKeepsTheBudget covers a market whose budget no side
// qualifies for: it stays in the budget for the finalize path.
func TestSettleWithoutProvidersKeepsTheBudget(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrapClosable(cur, t, "Settle empty market", 1_000_000)

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(40_000)
	FundBudget(cross(cur), marketId, 40_000)
	pamm.CloseMarket(cross(cur), marketId)

	distributed, _ := SettleRebalanceBudget(cross(cur), marketId)
	if !distributed.IsZero() {
		t.Fatalf("a market without providers distributed %s", distributed.String())
	}
	if BudgetOf(marketId).String() != "40000" {
		t.Fatalf("budget: %s", BudgetOf(marketId).String())
	}
}

// TestFinalizeMarketSendsTheBudgetToTheTreasury covers the path that keeps the
// budget of a resolved market from being orphaned.
func TestFinalizeMarketSendsTheBudgetToTheTreasury(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrapClosable(cur, t, "Finalize market", 1_000_000)

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(30_000)
	FundBudget(cross(cur), marketId, 30_000)

	// Resolve the market through its resolver.
	pamm.CloseMarket(cross(cur), marketId)
	pamm.Resolve(cross(cur), marketId, true)

	before := coinBalanceOf(alice())
	if IsFinalized(marketId) {
		t.Fatal("finalized before FinalizeMarket")
	}
	total := FinalizeMarket(cross(cur), marketId)
	if total.String() != "30000" || !IsFinalized(marketId) {
		t.Fatalf("finalized: %s", total.String())
	}
	if !BudgetOf(marketId).IsZero() {
		t.Fatalf("budget left: %s", BudgetOf(marketId).String())
	}
	if got := coinBalanceOf(alice()) - before; got != 30_000 {
		t.Fatalf("treasury received %d", got)
	}
	// A second finalize pays nothing.
	if !FinalizeMarket(cross(cur), marketId).IsZero() {
		t.Fatal("a second finalize paid again")
	}
}

// mintTo has Carol pay for a pair of shares that the market realm mints to a
// receiver, as a paid MsgCall of its Split would.
var mintTo = func(cur realm, market string, amount int64, to address) {
	testing.SetRealm(testing.NewUserRealm(carol()))
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(pammRealmAddr(), coins)
	testing.SetOriginSend(coins)
	pamm.Split(cross(cur), market, amount, to)
	testing.SetOriginSend(chain.NewCoins())
}

// RedeemVaultWinningShares needs a resolved market and redeems only winning
// shares that no deposit owns: neither a provider's deposit nor shares someone
// sent to the router. FinalizeMarket finalizes all the same, and the provider
// withdraws afterwards (VAULT-SPEC D4).
func TestRedeemTakesOnlyOwnerlessWinningShares(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	useTestTreasury()
	marketId := bootstrapClosable(cur, t, "Redeem guards market", 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	if _, source := Buy(cross(cur), marketId, true, 100_000, 0, bob()); source != "mint" {
		t.Fatalf("source: %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	// Shares sent to the router outside the vault belong to no market book.
	mintTo(cur, marketId, 5_000, routerAddr())

	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "redeem an open market", func() {
		RedeemVaultWinningShares(cross(cur), marketId)
	})
	pamm.CloseMarket(cross(cur), marketId)
	pamm.Resolve(cross(cur), marketId, false)
	m := pamm.GetMarket(marketId)
	if payout := RedeemVaultWinningShares(cross(cur), marketId); !payout.IsZero() {
		t.Fatalf("redeem paid %s with no ownerless shares", payout.String())
	}
	yes, no, _ := VaultState(marketId)
	if !yes.IsZero() || !no.Eq(math.I64(100_000)) ||
		!shares.BalanceOf(routerAddr(), m.NoId).Eq(math.I64(105_000)) {
		t.Fatalf("vault %s YES and %s NO", yes.String(), no.String())
	}
	if total := FinalizeMarket(cross(cur), marketId); !total.IsZero() || !IsFinalized(marketId) {
		t.Fatalf("finalize paid %s", total.String())
	}
	if !HasNoDeposit(marketId, bob()) {
		t.Fatal("finalization removed the provider's deposit")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	out, _ := WithdrawFromVault(cross(cur), marketId, false, 100_000, bob())
	eqUint(t, "withdrawn after the finalization", out, 100_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	if total := FinalizeMarket(cross(cur), marketId); !total.IsZero() {
		t.Fatalf("a repeat finalize paid %s", total.String())
	}
	if !shares.BalanceOf(routerAddr(), m.NoId).Eq(math.I64(5_000)) {
		t.Fatal("the shares sent to the router were redeemed")
	}
}

// A withdrawal after the close freezes the budget first, so a later
// settlement allocates nothing and returns zero (VAULT-SPEC D6.3, D6.5).
func TestSettlementAfterAFreezeReturnsZero(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Freeze by withdrawal", 0)
	depositSide(cur, bob(), market, true, 1_000)
	depositSide(cur, carol(), market, true, 3_000)
	fundBudget(cur, market, 4_000)
	passTime(600)
	closeEarly(cur, market)
	passTime(600)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	_, earned := WithdrawFromVault(cross(cur), market, true, 1_000, bob())
	eqUint(t, "reward realized by the withdrawal", earned, 1_000)
	frozen, _, yesPot, _, _ := IncentiveState(market)
	if !frozen || !yesPot.Eq(math.I64(4_000)) {
		t.Fatal("the withdrawal did not freeze the budget")
	}
	distributed, merged := SettleRebalanceBudget(cross(cur), market)
	if !distributed.IsZero() || !merged.IsZero() {
		t.Fatalf("settlement after the freeze returned %s and %s", distributed.String(), merged.String())
	}
	eqUint(t, "pot after the late settlement", getVault(market).yes.pot, 4_000)
	checkVaultBooks(t, market, "late settlement")
}

// An early close by the resolver ends the market's life at the actual close:
// L stops there, later time adds nothing, and providers exit through the
// public methods with their pots (VAULT-SPEC D6.1, D6.4).
func TestEarlyCloseEndsShareTime(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Early close", 0)
	start := nowUnix()
	depositSide(cur, bob(), market, true, 2_000)
	passTime(1_200)
	depositSide(cur, carol(), market, false, 1_000)
	fundBudget(cur, market, 9_000)
	passTime(600)
	closeEarly(cur, market)
	closed := nowUnix()
	if closed >= pamm.GetMarket(market).Close+1 || closed-start != 1_800 {
		t.Fatalf("closed after %d s", closed-start)
	}
	passTime(7_200)
	yesL, noL := ExposureOf(market)
	if !yesL.Eq(shareSeconds(2_000, 1_800)) || !noL.Eq(shareSeconds(1_000, 600)) {
		t.Fatalf("L %s and %s", yesL.String(), noL.String())
	}
	for _, who := range []address{bob(), carol()} {
		testing.SetRealm(testing.NewUserRealm(who))
		ageDeposit(market, who)
		for _, isYes := range []bool{true, false} {
			if HasYesDeposit(market, who) && isYes || HasNoDeposit(market, who) && !isYes {
				WithdrawFromVault(cross(cur), market, isYes, 1<<62, who)
			}
		}
	}
	// YES averages 2,000 shares and NO 1,000 / 3 over the 1,800 s: at 5000
	// the YES pot is 9,000 * 2,000 / (2,000 + 333.33...).
	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "YES pot", ClaimProceeds(cross(cur), market, bob()), 7_714)
	testing.SetRealm(testing.NewUserRealm(carol()))
	eqUint(t, "NO pot", ClaimProceeds(cross(cur), market, carol()), 1_286)
	checkVaultBooks(t, market, "early close exits")
}
