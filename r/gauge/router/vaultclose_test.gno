package router

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
)

// Removal of a collected position (VAULT-SPEC D8). Only the owner's
// successful withdrawal or claim removes the record, at its end, once neither
// side keeps a deposit, pending collateral or share-time whose part of a pot
// is not realized. Every other position stays, whatever its whole shares, its
// age, the budget or the market's finalization. vaultclose_filetest.gno checks
// the event.

func frank() address {
	return testutils.TestAddress("frank")
}

// listsMarket reports whether GetUserActivePositions lists the market for the
// user.
func listsMarket(market string, who address) bool {
	for _, m := range GetUserActivePositions(who, 100) {
		if m == market {
			return true
		}
	}
	return false
}

// readsAbsent fails unless the router's views and entry points treat the user
// as an account that never deposited in the market.
func readsAbsent(cur realm, t *testing.T, market string, who address) {
	t.Helper()
	if getPositionIfAny(market, who) != nil {
		t.Fatal("the collected position is still stored")
	}
	yesScore, noScore := ScoreOf(market, who)
	yesUnits, noUnits, claimable := PositionOf(market, who)
	yesReward, noReward := RewardOf(market, who)
	full := GetUserFullPosition(market, who)
	for _, v := range []*uint256.Uint{yesScore, noScore, yesUnits, noUnits, claimable, yesReward, noReward,
		full.YesVaultUnits, full.NoVaultUnits, full.Claimable} {
		if !v.IsZero() {
			t.Fatal("a view reads a value of the removed position")
		}
	}
	if HasYesDeposit(market, who) || HasNoDeposit(market, who) || WithdrawCooldownRemaining(market, who) != 0 ||
		listsMarket(market, who) {
		t.Fatal("a view still sees the removed position")
	}
	mustPanic(t, "preview of a removed position", func() {
		PreviewVaultWithdrawal(market, who, true, math.I64(1))
	})
	testing.SetRealm(testing.NewUserRealm(who))
	mustAbort(t, "claim of a removed position", func() {
		ClaimProceeds(cross(cur), market, who)
	})
	testing.SetRealm(testing.NewUserRealm(who))
	mustAbort(t, "withdrawal of a removed position", func() {
		WithdrawFromVault(cross(cur), market, true, 1, who)
	})
}

// sideTotals are the lifetime totals, counters and reserved funds of a side.
type sideTotals struct {
	deposits, participants                                         int
	total, unowned, collateral, ownedTime, pot, credited, released *uint256.Uint
}

func totalsOf(s *vaultSide) sideTotals {
	return sideTotals{s.deposits, s.participants, s.total.Clone(), s.unowned.Clone(), s.collateral.Clone(),
		s.ownedTime.Clone(), s.pot.Clone(), s.credited.Clone(), s.released.Clone()}
}

func (a sideTotals) eq(b sideTotals) bool {
	return a.deposits == b.deposits && a.participants == b.participants && a.total.Eq(b.total) &&
		a.unowned.Eq(b.unowned) && a.collateral.Eq(b.collateral) && a.ownedTime.Eq(b.ownedTime) &&
		a.pot.Eq(b.pot) && a.credited.Eq(b.credited) && a.released.Eq(b.released)
}

// A provider on both sides withdraws both after the close, which leaves its
// sale gain and reward as pending collateral, and then claims. The claim pays
// what the position showed and removes the record. The side totals, counters
// and reserved funds stay as they were, another provider's position stays,
// and the account reads as absent.
func TestCollectedPositionIsRemovedAtTheLastClaim(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	market := pricedClosable(cur, t, "Removal at the last claim")
	useTestTreasury()
	depositSide(cur, bob(), market, true, 7_000)
	depositSide(cur, bob(), market, false, 3_000)
	depositSide(cur, carol(), market, true, 3_000)
	fundBudget(cur, market, 10_000)
	passTime(600)
	buyFromVault(cur, market, true, math.I64(4_000))
	passTime(600)
	closeEarly(cur, market)

	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, true, 1<<62, bob())
	WithdrawFromVault(cross(cur), market, false, 1<<62, bob())
	p := getPositionIfAny(market, bob())
	if p == nil || p.yes.pending.IsZero() || p.no.pending.IsZero() {
		t.Fatal("a withdrawal that left pending collateral removed the position")
	}
	yesScore, noScore := ScoreOf(market, bob())
	if yesScore.IsZero() || noScore.IsZero() || !yesScore.Eq(p.yes.score) || !noScore.Eq(p.no.score) {
		t.Fatal("the scores the removal reports are not the final scores")
	}
	_, _, shown := PositionOf(market, bob())
	v := getVault(market)
	yesBefore, noBefore, budget, stored := totalsOf(v.yes), totalsOf(v.no), v.Budget.Clone(), positions.Size()

	if paid := ClaimProceeds(cross(cur), market, bob()); !paid.Eq(shown) {
		t.Fatalf("Bob claimed %s of the %s shown", paid.String(), shown.String())
	}
	if positions.Size() != stored-1 || !totalsOf(v.yes).eq(yesBefore) || !totalsOf(v.no).eq(noBefore) ||
		!v.Budget.Eq(budget) {
		t.Fatal("the removal changed a side total, a counter or the budget")
	}
	readsAbsent(cur, t, market, bob())
	if getPositionIfAny(market, carol()) == nil {
		t.Fatal("another provider's position was removed")
	}
	checkVaultBooks(t, market, "removal")
	checkRewards(t, market, "removal")

	exitAndClaim(cur, t, market, carol())
	readsAbsent(cur, t, market, carol())
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, true)
	FinalizeMarket(cross(cur), market)
	if routerBalance() != 0 || positions.Size() != 0 {
		t.Fatalf("the router keeps %d and %d positions", routerBalance(), positions.Size())
	}
}

// With no budget and no sale, a withdrawal after the close leaves nothing to
// claim, so the withdrawal itself removes the position.
func TestWithdrawalRemovesAPositionWithNothingToClaim(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Removal at the withdrawal", 0)
	depositSide(cur, dave(), market, false, 500)
	passTime(300)
	closeEarly(cur, market)
	testing.SetRealm(testing.NewUserRealm(dave()))
	ageDeposit(market, dave())
	out, earned := WithdrawFromVault(cross(cur), market, false, 500, dave())
	eqUint(t, "NO shares withdrawn", out, 500)
	eqUint(t, "collateral earned", earned, 0)
	readsAbsent(cur, t, market, dave())
	checkVaultBooks(t, market, "removal at the withdrawal")
}

// Positions that still hold a right stay through the close, finalizations,
// other providers' operations and 400 days without activity: share-time from
// before any budget was funded, share-time of a provider that left before the
// close, a deposit worth less than one whole share, collateral withdrawn but
// not claimed, and a dormant deposit. Each owner later collects exactly what
// the position view showed, and only its own last withdrawal or claim removes
// its record.
func TestPositionsWithRightsStay(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	market := pricedClosable(cur, t, "Positions with rights stay")
	useTestTreasury()
	depositSide(cur, erin(), market, true, 1_000)
	depositSide(cur, dave(), market, false, 2_000)
	depositSide(cur, frank(), market, false, 3_000)
	depositSide(cur, carol(), market, true, 5)
	depositSide(cur, bob(), market, true, 50_000)
	passTime(600)

	// Erin leaves while no budget exists. A budget funded later rewards her
	// share-time, so her position stays.
	testing.SetRealm(testing.NewUserRealm(erin()))
	ageDeposit(market, erin())
	WithdrawFromVault(cross(cur), market, true, 1_000, erin())
	if getPositionIfAny(market, erin()) == nil {
		t.Fatal("share-time that a later budget can reward lost its position")
	}
	fundBudget(cur, market, 100_000)
	// The sale leaves Carol about half a share.
	buyFromVault(cur, market, true, math.I64(45_000))
	passTime(600)
	testing.SetRealm(testing.NewUserRealm(dave()))
	ageDeposit(market, dave())
	WithdrawFromVault(cross(cur), market, false, 2_000, dave())
	passTime(600)
	closeEarly(cur, market)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, true)
	FinalizeMarket(cross(cur), market)

	holders := []address{erin(), dave(), frank(), carol(), bob()}
	shown := []int64{}
	for _, who := range holders {
		_, _, c := PositionOf(market, who)
		if getPositionIfAny(market, who) == nil || c.IsZero() {
			t.Fatal("a position with a right is missing or shows nothing")
		}
		shown = append(shown, math.ToInt64(c))
	}
	passTime(400 * 86400)
	testing.SetRealm(testing.NewUserRealm(alice()))
	FinalizeMarket(cross(cur), market)
	for i, who := range holders {
		if _, _, c := PositionOf(market, who); getPositionIfAny(market, who) == nil || !c.Eq(math.I64(shown[i])) {
			t.Fatalf("holder %d shows %s after 400 days, %d before", i, c.String(), shown[i])
		}
	}

	// Carol's claim pays her gain and reward and leaves a deposit of less than
	// one whole share, which keeps her position.
	testing.SetRealm(testing.NewUserRealm(carol()))
	carolPaid := math.ToInt64(ClaimProceeds(cross(cur), market, carol()))
	if units, _, _ := PositionOf(market, carol()); getPositionIfAny(market, carol()) == nil ||
		!HasYesDeposit(market, carol()) || !units.IsZero() {
		t.Fatal("a deposit below one whole share lost its position")
	}
	// Bob withdraws without claiming; his pending collateral keeps the position.
	testing.SetRealm(testing.NewUserRealm(bob()))
	WithdrawFromVault(cross(cur), market, true, 1<<62, bob())
	if p := getPositionIfAny(market, bob()); p == nil || p.yes.pending.IsZero() {
		t.Fatal("pending collateral lost its position")
	}
	checkVaultBooks(t, market, "rights kept")
	checkRewards(t, market, "rights kept")

	for i, who := range holders {
		paid := exitAndClaim(cur, t, market, who).collateral
		if who == carol() {
			paid += carolPaid
		}
		if paid != shown[i] {
			t.Fatalf("holder %d collected %d of the %d shown", i, paid, shown[i])
		}
		readsAbsent(cur, t, market, who)
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	FinalizeMarket(cross(cur), market)
	if routerBalance() != 0 || positions.Size() != 0 {
		t.Fatalf("the router keeps %d and %d positions", routerBalance(), positions.Size())
	}
}

// collectRun runs one market in which Bob holds both sides and returns what
// Bob, Carol and Dave collected and what the treasury received. With
// finalizeFirst the market is finalized before anyone collects. With
// extraClaims Bob also claims while trading and between his two withdrawals.
// That claim removes nothing while his other side holds a deposit, and his
// last withdrawal then leaves nothing to claim, so the withdrawal removes the
// position. Every run ends with all positions removed, a repeated
// finalization that pays nothing and repeated claims that abort.
var collectRun = func(cur realm, t *testing.T, finalizeFirst, extraClaims bool) ([]int64, int64) {
	t.Helper()
	resetRealm()
	market := pricedClosable(cur, t, "Payouts with removal "+boolString(finalizeFirst)+" "+boolString(extraClaims))
	useTestTreasury()
	depositSide(cur, bob(), market, true, 6_000)
	depositSide(cur, bob(), market, false, 4_000)
	depositSide(cur, carol(), market, true, 2_000)
	depositSide(cur, dave(), market, false, 3_000)
	fundBudget(cur, market, 50_003)
	passTime(600)
	bobPaid := int64(0)
	buyFromVault(cur, market, true, math.I64(3_000))
	if extraClaims {
		testing.SetRealm(testing.NewUserRealm(bob()))
		ageDeposit(market, bob())
		bobPaid += math.ToInt64(ClaimProceeds(cross(cur), market, bob()))
	}
	passTime(600)
	buyFromVault(cur, market, false, math.I64(2_000))
	passTime(600)
	closeEarly(cur, market)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, true)
	before := coinBalanceOf(treasuryAddr())
	if finalizeFirst {
		FinalizeMarket(cross(cur), market)
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, true, 1<<62, bob())
	if extraClaims {
		bobPaid += math.ToInt64(ClaimProceeds(cross(cur), market, bob()))
	}
	if !HasNoDeposit(market, bob()) || getPositionIfAny(market, bob()) == nil {
		t.Fatal("a position with a deposit on its other side was removed")
	}
	WithdrawFromVault(cross(cur), market, false, 1<<62, bob())
	// After the extra claim Bob's last withdrawal leaves nothing to claim and
	// removes the position itself.
	if removed := getPositionIfAny(market, bob()) == nil; removed != extraClaims {
		t.Fatalf("extra claims %v: the last withdrawal removed the position: %v", extraClaims, removed)
	}
	if !extraClaims {
		bobPaid += math.ToInt64(ClaimProceeds(cross(cur), market, bob()))
	}
	paid := []int64{bobPaid, exitAndClaim(cur, t, market, carol()).collateral,
		exitAndClaim(cur, t, market, dave()).collateral}
	for _, who := range []address{bob(), carol(), dave()} {
		readsAbsent(cur, t, market, who)
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	FinalizeMarket(cross(cur), market)
	if !FinalizeMarket(cross(cur), market).IsZero() || routerBalance() != 0 || positions.Size() != 0 {
		t.Fatal("a repeated finalization paid, or the router kept collateral or positions")
	}
	return paid, coinBalanceOf(treasuryAddr()) - before
}

// Removal changes no payout: finalizing before or after the providers collect,
// and extra claims by a provider with two sides, give every provider and the
// treasury the same amounts (VAULT-SPEC D8, section 7).
func TestRemovalLeavesPayoutsUnchanged(cur realm, t *testing.T) {
	defer keepTreasury()()
	basePaid, baseTreasury := collectRun(cur, t, false, false)
	for _, run := range []struct{ finalizeFirst, extraClaims bool }{{true, false}, {false, true}, {true, true}} {
		paid, treasury := collectRun(cur, t, run.finalizeFirst, run.extraClaims)
		for i := range basePaid {
			if paid[i] != basePaid[i] {
				t.Fatalf("finalize first %v, extra claims %v: provider %d collected %d, not %d",
					run.finalizeFirst, run.extraClaims, i, paid[i], basePaid[i])
			}
		}
		if treasury != baseTreasury {
			t.Fatalf("finalize first %v, extra claims %v: treasury %d, not %d", run.finalizeFirst,
				run.extraClaims, treasury, baseTreasury)
		}
	}
	if basePaid[0] == 0 || basePaid[1] == 0 || basePaid[2] == 0 {
		t.Fatalf("a provider collected nothing: %v", basePaid)
	}
}
