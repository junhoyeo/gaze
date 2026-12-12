package router

import (
	"chain/banker"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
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
		math.I64(seed), alice())
	if !IsBootstrapped(marketId) {
		t.Fatal("market not bootstrapped")
	}
	return marketId
}

// TestSettleRebalanceBudget covers the settlement of a market that stopped
// trading: the balanced vault inventory becomes collateral and the budget is
// distributed to the providers.
func TestSettleRebalanceBudget(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrapClosable(cur, t, "Settle budget market", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	InitTreasury(cross(cur), alice())

	// A buyer mints a position, which leaves the opposite side in the vault.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	if _, source := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob()); source != "mint" {
		t.Fatalf("source: %s", source)
	}
	_, noBefore, _ := VaultState(marketId)
	if noBefore.IsZero() {
		t.Fatal("the vault holds no inventory")
	}

	// The buyer places part of its own position in the vault, so the inventory
	// becomes balanced and can be merged.
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, math.I64(50_000), bob())
	yesBefore, noBefore2, _ := VaultState(marketId)
	if yesBefore.IsZero() || noBefore2.IsZero() {
		t.Fatalf("the vault is not balanced: %s %s", yesBefore.String(), noBefore2.String())
	}

	// Post a budget, then close the market.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50_000)
	FundBudget(cross(cur), marketId, math.I64(50_000))
	if BudgetOf(marketId).String() != "50000" {
		t.Fatalf("budget: %s", BudgetOf(marketId).String())
	}
	pamm.CloseMarket(cross(cur), marketId)

	distributed, merged := SettleRebalanceBudget(cross(cur), marketId)
	if merged.IsZero() {
		t.Fatal("no shares were merged")
	}
	if !distributed.Eq(math.Add(math.I64(50_000), merged)) {
		t.Fatalf("distributed %s, merged %s", distributed.String(), merged.String())
	}
	if !BudgetOf(marketId).IsZero() {
		t.Fatalf("budget left over: %s", BudgetOf(marketId).String())
	}

	// The providers collect the pot through the accumulator.
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	yesOut, _ := WithdrawFromVault(cross(cur), marketId, true, math.I64(50_000), bob())
	noOut, _ := WithdrawFromVault(cross(cur), marketId, false, math.I64(100_000), bob())
	// Each side kept its floor share, so 49,999 pairs merged.
	eqUint(t, "merged YES position", yesOut, 1)
	eqUint(t, "remaining NO inventory", noOut, 50_001)
	claimed := ClaimProceeds(cross(cur), marketId, bob())
	if !claimed.Eq(distributed) || !invariantOk(marketId) {
		t.Fatal("the provider did not receive the merged collateral and budget")
	}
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

// TestSettleWithoutProvidersKeepsTheBudget covers a market whose providers left:
// the pot stays in the budget so that the finalize path can send it on.
func TestSettleWithoutProvidersKeepsTheBudget(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrapClosable(cur, t, "Settle empty market", 1_000_000)

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(40_000)
	FundBudget(cross(cur), marketId, math.I64(40_000))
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
	InitTreasury(cross(cur), alice())
	fundRouter(30_000)
	FundBudget(cross(cur), marketId, math.I64(30_000))

	// Resolve the market through its resolver.
	pamm.CloseMarket(cross(cur), marketId)
	pamm.Resolve(cross(cur), marketId, true)

	before := coinBalanceOf(alice())
	total := FinalizeMarket(cross(cur), marketId)
	if total.String() != "30000" {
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

// TestRedeemRequiresResolutionAndNoProviders covers the guards of the redeem
// path.
func TestRedeemRequiresResolutionAndNoProviders(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrapClosable(cur, t, "Redeem guards market", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	InitTreasury(cross(cur), alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())

	// An open market cannot be redeemed.
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "redeem an open market", func() {
		RedeemVaultWinningShares(cross(cur), marketId)
	})

	// A resolved market with providers cannot be redeemed either.
	pamm.CloseMarket(cross(cur), marketId)
	pamm.Resolve(cross(cur), marketId, true)
	mustAbort(t, "redeem with providers", func() {
		RedeemVaultWinningShares(cross(cur), marketId)
	})

	// Once the provider takes its vault units, the vault holds no winning shares
	// and the redeem pays nothing without aborting.
	testing.SetRealm(testing.NewUserRealm(bob()))
	_, noUnits, _ := PositionOf(marketId, bob())
	if noUnits.IsZero() {
		t.Fatal("the buyer holds no vault units")
	}
	ageDeposit(marketId, bob())
	WithdrawFromVault(cross(cur), marketId, false, noUnits, bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	if payout := RedeemVaultWinningShares(cross(cur), marketId); !payout.IsZero() {
		t.Fatalf("redeem paid %s without vault inventory", payout.String())
	}
	// The finalized value is zero as well, because the budget was empty.
	if total := FinalizeMarket(cross(cur), marketId); !total.IsZero() {
		t.Fatalf("finalize paid %s", total.String())
	}
}

// TestFinalizeReturnsZeroWithProviders covers the silent path of the finalize
// call, which allows a batch to skip a market that is not ready.
func TestFinalizeReturnsZeroWithProviders(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrapClosable(cur, t, "Finalize providers market", 0)
	testing.SetRealm(testing.NewUserRealm(alice()))
	InitTreasury(cross(cur), alice())

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), marketId)
	pamm.Resolve(cross(cur), marketId, true)

	if total := FinalizeMarket(cross(cur), marketId); !total.IsZero() {
		t.Fatalf("finalize served a market with providers: %s", total.String())
	}
	// The provider still holds its position.
	yes, no, _ := PositionOf(marketId, bob())
	if yes.IsZero() && no.IsZero() {
		t.Fatal("the provider position was cleared")
	}
}

// TestTreasuryIsConfiguredOnce covers the treasury configuration guard.
func TestTreasuryIsConfiguredOnce(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	InitTreasury(cross(cur), alice())
	if Treasury() != alice() {
		t.Fatalf("treasury: %s", Treasury().String())
	}
	// A second init from another account does nothing.
	testing.SetRealm(testing.NewUserRealm(bob()))
	InitTreasury(cross(cur), bob())
	if Treasury() != alice() {
		t.Fatalf("treasury changed: %s", Treasury().String())
	}
	// Only the treasury may hand the role over.
	mustAbort(t, "hand over the treasury", func() {
		SetTreasury(cross(cur), bob())
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetTreasury(cross(cur), bob())
	if Treasury() != bob() {
		t.Fatalf("treasury: %s", Treasury().String())
	}
}
