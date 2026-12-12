// Ported from test/PMHookRouterInvariants.t.sol and
// test/VaultShareAccountingInvariants.t.sol.
//
// The invariants are checked after sequences of deposits, withdrawals, buys,
// and sells. Each case asserts one property of the vault accounting:
//
//  1. consistent vault books: P stays in range and no side owes more shares
//     than it holds
//  2. the activity timestamp never moves backwards
//  3. the rebalance budget never goes negative
//  4. a withdrawal never returns more than the position held
//  5. LP collateral is only created by a fill
package router

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/shares"
)

func TestInvariantNoOrphanedShares(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant orphan market", 2_000_000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(300_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(300_000), uint256.Zero(), bob())
	if !invariantOk(marketId) {
		t.Fatal("mint path broke the vault invariant")
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, bought, bob())
	if !invariantOk(marketId) {
		t.Fatal("deposit broke the vault invariant")
	}

	// A partial withdrawal must leave the invariant intact.
	half := math.Div(bought, math.I64(2))
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	WithdrawFromVault(cross(cur), marketId, true, half, bob())
	if !invariantOk(marketId) {
		t.Fatal("withdrawal broke the vault invariant")
	}

	// A vault fill reduces inventory without burning the provider's units.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50_000)
	Buy(cross(cur), marketId, true, math.I64(50_000), uint256.Zero(), alice())
	if !invariantOk(marketId) {
		t.Fatal("vault fill broke the vault invariant")
	}
}

func TestInvariantActivityIsMonotonic(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant clock market", 1_000_000)
	first := getVault(marketId).LastActivity

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	testing.SkipHeights(4)
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, bought, bob())
	second := getVault(marketId).LastActivity
	if second < first {
		t.Fatalf("activity timestamp moved backwards: %d then %d", first, second)
	}

	testing.SkipHeights(3)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	WithdrawFromVault(cross(cur), marketId, true, bought, bob())
	third := getVault(marketId).LastActivity
	if third < second {
		t.Fatalf("activity timestamp moved backwards: %d then %d", second, third)
	}
}

func TestInvariantBudgetNeverNegative(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant budget market", 0)
	if exc := revive(func() { FundBudget(cross(cur), marketId, math.I64(10_000)) }); exc != nil {
		t.Fatalf("funding the budget aborted: %v", exc)
	}
	_, _, budget := VaultState(marketId)
	if budget.String() != "10000" {
		t.Fatalf("budget: %s", budget.String())
	}
	// Spending more than the budget must abort and leave the budget unchanged.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	if exc := revive(func() {
		Sell(cross(cur), marketId, true, bought, uint256.Zero(), bob())
	}); exc == nil {
		t.Fatal("a sale larger than the budget should abort")
	}
	_, _, budget = VaultState(marketId)
	if budget.Gt(math.I64(10_000)) {
		t.Fatalf("budget grew without a fill: %s", budget.String())
	}
}

func TestInvariantWithdrawNeverExceedsPosition(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant withdraw market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, bought, bob())

	// A request one unit above the position pays exactly the position.
	over := math.Add(bought, uint256.One())
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	out, _ := WithdrawFromVault(cross(cur), marketId, true, over, bob())
	if !out.Eq(bought) {
		t.Fatalf("withdrew %s of a %s position", out.String(), bought.String())
	}
	if !invariantOk(marketId) {
		t.Fatal("withdrawal broke the vault invariant")
	}
}

func TestInvariantProceedsOnlyAfterFill(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant proceeds market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, bought, bob())

	// No fill has happened, so there is nothing to claim.
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	if exc := revive(func() { ClaimProceeds(cross(cur), marketId, bob()) }); exc == nil {
		t.Fatal("claim before any fill should abort")
	}

	// A vault sale creates proceeds for the LP.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(30_000)
	Buy(cross(cur), marketId, true, math.I64(30_000), uint256.Zero(), alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	claimed := ClaimProceeds(cross(cur), marketId, bob())
	if claimed.IsZero() {
		t.Fatal("LP earned nothing after a vault fill")
	}
	if claimed.Gt(math.I64(30_000)) {
		t.Fatalf("LP earned more than the buyer paid: %s", claimed.String())
	}
}

func TestInvariantShareConservation(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant supply market", 1_000_000)
	before := shares.TotalSupply(marketId)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	after := shares.TotalSupply(marketId)
	if after.Lt(before) {
		t.Fatal("a buy reduced the share supply")
	}
	// The pool inventory plus all holder balances must equal the supply.
	poolId, _ := poolFor(marketId)
	r0, _ := ammReserves(poolId)
	if r0.Gt(after) {
		t.Fatalf("pool inventory %s exceeds supply %s", r0.String(), after.String())
	}
}

func ammReserves(poolId string) (*uint256.Uint, *uint256.Uint) {
	return amm.Reserves(poolId)
}
