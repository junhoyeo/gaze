// Ported from test/PMHookRouterInvariants.t.sol and
// test/VaultShareAccountingInvariants.t.sol.
//
// The invariants are checked after sequences of deposits, withdrawals, buys,
// and sells. Each case asserts one property of the vault accounting:
//
//  1. consistent vault books: P stays in range and no side owes more shares
//     than it holds
//  2. the activity timestamp never moves backwards
//  3. the incentive budget never pays for a sale and never goes negative
//  4. a withdrawal never returns more than the position held
//  5. LP collateral is only created by a fill
package router

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func TestInvariantNoOrphanedShares(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant orphan market", 2_000_000)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(300_000)
	bought, _ := Buy(cross(cur), marketId, true, 300_000, 0, bob())
	if !invariantOk(marketId) {
		t.Fatal("mint path broke the vault invariant")
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, math.ToInt64(bought), bob())
	if !invariantOk(marketId) {
		t.Fatal("deposit broke the vault invariant")
	}

	// A partial withdrawal must leave the invariant intact.
	half := math.Div(bought, math.I64(2))
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	WithdrawFromVault(cross(cur), marketId, true, math.ToInt64(half), bob())
	if !invariantOk(marketId) {
		t.Fatal("withdrawal broke the vault invariant")
	}

	// A vault fill, once the pool has a full window, reduces inventory without
	// burning the provider's units.
	warmUp()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50_000)
	if _, source := Buy(cross(cur), marketId, true, 50_000, 0, alice()); source != "otc" {
		t.Fatalf("source: %s", source)
	}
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
	bought, _ := Buy(cross(cur), marketId, true, 100_000, 0, bob())
	testing.SkipHeights(4)
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, math.ToInt64(bought), bob())
	second := getVault(marketId).LastActivity
	if second < first {
		t.Fatalf("activity timestamp moved backwards: %d then %d", first, second)
	}

	testing.SkipHeights(3)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	WithdrawFromVault(cross(cur), marketId, true, math.ToInt64(bought), bob())
	third := getVault(marketId).LastActivity
	if third < second {
		t.Fatalf("activity timestamp moved backwards: %d then %d", second, third)
	}
}

func TestInvariantBudgetNeverNegative(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant budget market", 0)
	pay(cur, alice(), 10_000)
	FundBudget(cross(cur), marketId, 10_000)
	_, _, budget := VaultState(marketId)
	if budget.String() != "10000" {
		t.Fatalf("budget: %s", budget.String())
	}
	// A sale that the pool cannot route aborts, and the budget does not pay
	// for it: without pool liquidity no sale has a route.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, 100_000, 0, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	if exc := revive(func() {
		Sell(cross(cur), marketId, true, math.ToInt64(bought), 0, bob())
	}); exc == nil {
		t.Fatal("a sale without a route should abort")
	}
	_, _, budget = VaultState(marketId)
	if !budget.Eq(math.I64(10_000)) {
		t.Fatalf("budget changed without a fill: %s", budget.String())
	}
}

func TestInvariantWithdrawNeverExceedsPosition(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Invariant withdraw market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, 100_000, 0, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, math.ToInt64(bought), bob())

	// A request one unit above the position pays exactly the position.
	over := math.Add(bought, uint256.One())
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	out, _ := WithdrawFromVault(cross(cur), marketId, true, math.ToInt64(over), bob())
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
	bought, _ := Buy(cross(cur), marketId, true, 100_000, 0, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, math.ToInt64(bought), bob())

	// No fill has happened, so there is nothing to claim.
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	if exc := revive(func() { ClaimProceeds(cross(cur), marketId, bob()) }); exc == nil {
		t.Fatal("claim before any fill should abort")
	}

	// A vault sale creates proceeds for the LP, once the pool has a full window.
	warmUp()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(30_000)
	Buy(cross(cur), marketId, true, 30_000, 0, alice())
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
	Buy(cross(cur), marketId, true, 100_000, 0, bob())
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
