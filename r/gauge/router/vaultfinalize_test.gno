package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/pamm"
)

func treasuryAddr() address {
	return address("g1treasury000000000000000000000000000000")
}

// useTestTreasury points the treasury at treasuryAddr. Realm storage outlives
// a test function, so an earlier test may already have configured it.
func useTestTreasury() {
	treasury = treasuryAddr()
}

// exitSide withdraws a provider's whole deposit on one side without claiming.
func exitSide(cur realm, market string, who address, isYes bool) {
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	WithdrawFromVault(cross(cur), market, isYes, math.I64(1<<62), who)
}

func TestFinalizeSendsCollateralDustAndKeepsPendingClaimable(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Finalize collateral dust", 0)
	useTestTreasury()

	// Three providers with sizes that do not divide the sale proceeds.
	depositSide(cur, bob(), market, false, 100_001)
	depositSide(cur, carol(), market, false, 33_333)
	depositSide(cur, dave(), market, true, 77_777)
	depositSide(cur, bob(), market, true, 1_234)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(25_253)
	Buy(cross(cur), market, false, math.I64(25_253), zero(), alice())
	fundRouter(13_331)
	Buy(cross(cur), market, true, math.I64(13_331), zero(), alice())

	// The buyer may have minted the remainder, which makes it a provider too.
	providers := []address{alice(), bob(), carol(), dave()}
	for _, who := range providers {
		for _, isYes := range []bool{true, false} {
			if p := getPositionIfAny(market, who); p != nil && !p.stake(isYes).amount.IsZero() {
				exitSide(cur, market, who, isYes)
			}
		}
	}
	pending := []int64{}
	owed := int64(0)
	for _, who := range providers {
		_, _, p := PositionOf(market, who)
		pending = append(pending, math.ToInt64(p))
		owed += math.ToInt64(p)
	}
	v := getVault(market)
	dust := math.ToInt64(math.Add(v.yes.collateral, v.no.collateral))
	if dust == 0 {
		t.Fatal("the sequence left no collateral dust to sweep")
	}
	if routerBalance() != owed+dust {
		t.Fatalf("router holds %d, owes %d plus %d dust", routerBalance(), owed, dust)
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	pamm.Resolve(cross(cur), market, true)
	before := coinBalanceOf(treasuryAddr())
	total := FinalizeMarket(cross(cur), market)
	got := coinBalanceOf(treasuryAddr()) - before
	if got != math.ToInt64(total) || got < dust {
		t.Fatalf("treasury received %d of finalized %s, dust %d", got, total.String(), dust)
	}
	if routerBalance() != owed {
		t.Fatalf("router holds %d after finalize, owes %d", routerBalance(), owed)
	}

	// Pending collateral is never swept: every provider claims all of it.
	for i, who := range providers {
		if pending[i] == 0 {
			continue
		}
		testing.SetRealm(testing.NewUserRealm(who))
		if claimed := ClaimProceeds(cross(cur), market, who); math.ToInt64(claimed) != pending[i] {
			t.Fatalf("provider %d claimed %s of %d", i, claimed.String(), pending[i])
		}
	}
	if routerBalance() != 0 {
		t.Fatalf("router kept %d", routerBalance())
	}
	if !FinalizeMarket(cross(cur), market).IsZero() {
		t.Fatal("a second finalize paid again")
	}
}

// clearedMarket leaves one ownerless YES share in the vault: Bob and Carol hold
// 4.9 and 2.1 of the 7 shares left after a sale, take their whole shares, and
// the last exit resets the side with U = D * F. A budget of 1,000 is funded
// while the market trades, and the market is then resolved.
var clearedMarket = func(cur realm, t *testing.T, desc string) string {
	resetRealm()
	market := bootstrapClosable(cur, t, desc, 0)
	useTestTreasury()
	depositSide(cur, bob(), market, true, 7)
	depositSide(cur, carol(), market, true, 3)
	buyFromVault(cur, market, true, math.I64(3))
	for _, who := range []address{alice(), bob(), carol()} {
		exitEverything(cur, t, market, who)
	}
	v := getVault(market)
	if v.yes.total.IsZero() || v.yes.unowned.IsZero() {
		t.Fatalf("the YES side holds %s shares and U %s", v.yes.total.String(), v.yes.unowned.String())
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(1_000)
	FundBudget(cross(cur), market, math.I64(1_000))
	testing.SetOriginSend(chain.NewCoins())
	pamm.CloseMarket(cross(cur), market)
	pamm.Resolve(cross(cur), market, true)
	return market
}

// Clearing a side's D also clears U, so a budget settlement after
// FinalizeMarket or RedeemVaultWinningShares does not abort (VAULT-SPEC 3.7,
// section 7 item 17).
func TestClearingASideClearsOwnerlessInventory(cur realm, t *testing.T) {
	defer keepTreasury()()
	for _, redeem := range []bool{false, true} {
		market := clearedMarket(cur, t, "Cleared side "+boolString(redeem))
		testing.SetRealm(testing.NewUserRealm(alice()))
		if redeem {
			RedeemVaultWinningShares(cross(cur), market)
		} else {
			FinalizeMarket(cross(cur), market)
		}
		v := getVault(market)
		for _, isYes := range []bool{true, false} {
			if !v.side(isYes).total.IsZero() || !v.side(isYes).unowned.IsZero() {
				t.Fatalf("redeem %v: a cleared side keeps D %s and U %s", redeem,
					v.side(isYes).total.String(), v.side(isYes).unowned.String())
			}
		}
		// FinalizeMarket swept the budget; RedeemVaultWinningShares left it.
		kept := int64(0)
		if redeem {
			kept = 1_000
		}
		SettleRebalanceBudget(cross(cur), market)
		eqUint(t, "budget kept for the treasury", BudgetOf(market), kept)
		checkVaultBooks(t, market, "settlement after clearing")
		FinalizeMarket(cross(cur), market)
		eqUint(t, "budget after the final sweep", BudgetOf(market), 0)
	}
}
