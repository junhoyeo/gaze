package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/pamm"
)

// A deposit whose whole shares read zero is still recorded: the views report
// it, FinalizeMarket finalizes without waiting for it, and its owner can still
// withdraw it afterwards, which frees dust for a later finalize call
// (VAULT-SPEC D4, 6.5, section 7 item 15).
func TestHasDepositReportsAFractionalDeposit(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	// The pool is deep enough for the vault to sell a million shares.
	market := bootstrapClosable(cur, t, "Fractional deposit views", 2_000_000)
	warmUp()
	useTestTreasury()
	if HasYesDeposit(market, bob()) || HasNoDeposit(market, bob()) {
		t.Fatal("a fresh user reports a deposit")
	}
	depositSide(cur, bob(), market, false, 1)
	depositSide(cur, carol(), market, false, 1_000_000)
	buyFromVault(cur, market, false, math.I64(999_998))
	if _, units, _ := PositionOf(market, bob()); !units.IsZero() {
		t.Fatalf("Bob's deposit reads %s shares", units.String())
	}
	if !HasNoDeposit(market, bob()) || HasYesDeposit(market, bob()) {
		t.Fatal("the views miss Bob's fractional NO deposit")
	}
	exitEverything(cur, t, market, carol())
	// Alice's purchase may have minted, which makes her a provider too.
	exitEverything(cur, t, market, alice())

	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	pamm.Resolve(cross(cur), market, false)
	FinalizeMarket(cross(cur), market)
	if !IsFinalized(market) || !HasNoDeposit(market, bob()) {
		t.Fatal("the finalization waited for or removed Bob's deposit")
	}
	exitEverything(cur, t, market, bob())
	if HasNoDeposit(market, bob()) {
		t.Fatal("the withdrawal did not remove Bob's deposit")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	if FinalizeMarket(cross(cur), market).IsZero() {
		t.Fatal("finalize swept nothing after the last exit")
	}
	checkVaultBooks(t, market, "final sweep")
}

func TestHasYesDepositTracksFractionalStake(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Fractional YES deposit view", 2_000_000)
	warmUp()
	depositSide(cur, bob(), market, true, 1)
	depositSide(cur, carol(), market, true, 1_000_000)
	buyFromVault(cur, market, true, math.I64(999_998))
	yes, _, _ := PositionOf(market, bob())
	if !yes.IsZero() || !HasYesDeposit(market, bob()) {
		t.Fatal("Bob must have a recorded YES deposit with zero whole shares")
	}
	exitSide(cur, market, bob(), true)
	if HasYesDeposit(market, bob()) {
		t.Fatal("the withdrawal did not remove Bob's YES deposit")
	}
}

// The position views include a provider's reward once the budget is frozen,
// also for a provider that already withdrew; before that they show none, and
// IncentiveState reports that the budget still waits for its freeze. Reading
// the views advances nothing (VAULT-SPEC D6.3, 6).
func TestViewsShowRewardsOnceTheBudgetIsFrozen(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Reward views", 0)
	depositSide(cur, bob(), market, true, 1_000)
	depositSide(cur, carol(), market, true, 3_000)
	depositSide(cur, carol(), market, false, 2_000)
	fundBudget(cur, market, 6_000)
	passTime(600)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, true, math.I64(1_000), bob())
	passTime(600)
	closeEarly(cur, market)

	v := getVault(market)
	last := v.budgetClock.last
	frozen, _, _, _, unallocated := IncentiveState(market)
	_, _, claimable := PositionOf(market, bob())
	yesReward, _ := RewardOf(market, bob())
	if frozen || !unallocated.Eq(math.I64(6_000)) || !claimable.IsZero() || !yesReward.IsZero() {
		t.Fatal("a reward showed before the budget froze")
	}
	if active := GetUserActivePositions(bob(), 10); len(active) != 1 || active[0] != market {
		t.Fatal("the exited provider's market is not listed")
	}
	yesScore, _ := ScoreOf(market, bob())
	yesL, noL := ExposureOf(market)
	if !yesScore.Eq(shareSeconds(1_000, 600)) || !yesL.Eq(math.Add(shareSeconds(4_000, 600), shareSeconds(3_000, 600))) ||
		!noL.Eq(shareSeconds(2_000, 1_200)) || v.budgetClock.last != last || v.budgetClock.frozen {
		t.Fatal("the views read the wrong share-time or advanced the vault")
	}

	SettleRebalanceBudget(cross(cur), market)
	// At 5000 YES averages 3,500 shares over the 1,200 s and NO 2,000:
	// YES gets 6,000 * 3,500 / 5,500.
	_, _, yesPot, noPot, _ := IncentiveState(market)
	eqUint(t, "YES pot", yesPot, 3_818)
	eqUint(t, "NO pot", noPot, 2_182)
	// Bob holds 600,000 of the 4,200,000 YES share-seconds, Carol the rest.
	_, _, claimable = PositionOf(market, bob())
	eqUint(t, "Bob's claimable", claimable, 545)
	full := GetUserFullPosition(market, bob())
	eqUint(t, "Bob's YES claimable", full.PendingYes, 545)
	_, _, claimable = PositionOf(market, carol())
	eqUint(t, "Carol's claimable", claimable, 3_272+2_182)
	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "Bob's claim", ClaimProceeds(cross(cur), market, bob()), 545)
	if active := GetUserActivePositions(bob(), 10); len(active) != 0 {
		t.Fatal("a provider with nothing left is listed")
	}
}

// Share-time counts as a position while it can still earn a part of the
// budget: before the close, and after it while the budget is nonzero. With an
// empty budget a provider who left holds nothing once the market closes
// (VAULT-SPEC D5).
func TestShareTimeCountsAsAPositionWhileABudgetIsPossible(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Position without a budget", 0)
	depositSide(cur, dave(), market, false, 500)
	passTime(300)
	testing.SetRealm(testing.NewUserRealm(dave()))
	ageDeposit(market, dave())
	WithdrawFromVault(cross(cur), market, false, math.I64(500), dave())
	p := getPositionIfAny(market, dave())
	if !p.hasPosition(market) {
		t.Fatal("share-time before the close is not a position")
	}
	// Another receiver cannot deposit for dave while it counts.
	testing.SetRealm(testing.NewUserRealm(erin()))
	fundRouter(10)
	mustAbort(t, "deposit for a provider with share-time", func() {
		MintAndVault(cross(cur), market, 10, true, dave())
	})
	testing.SetOriginSend(chain.NewCoins())
	closeEarly(cur, market)
	if p.hasPosition(market) {
		t.Fatal("share-time with an empty budget counts after the close")
	}
	if active := GetUserActivePositions(dave(), 10); len(active) != 0 {
		t.Fatal("a market with nothing to collect is listed")
	}
}

// ScoreOf reads time the vault has not added yet. The second provider's time
// snapshot is nonzero; the reads before any sync equal the scores after one,
// and reading twice gives the same value.
func TestScoreOfReadsTimeNotYetAdded(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Score preview", 0)
	depositSide(cur, bob(), market, true, 1_000)
	passTime(300)
	depositSide(cur, carol(), market, true, 3_000)
	passTime(600)
	bobScore, _ := ScoreOf(market, bob())
	carolScore, _ := ScoreOf(market, carol())
	again, _ := ScoreOf(market, carol())
	yesL, _ := ExposureOf(market)
	if !carolScore.Eq(again) || !carolScore.Eq(shareSeconds(3_000, 600)) || !bobScore.Eq(shareSeconds(1_000, 900)) ||
		!yesL.Eq(math.Add(shareSeconds(1_000, 300), shareSeconds(4_000, 600))) {
		t.Fatalf("Bob %s, Carol %s, L %s", bobScore.String(), carolScore.String(), yesL.String())
	}
	// A third deposit syncs the vault; the stored values match the reads.
	depositSide(cur, dave(), market, true, 1)
	v := getVault(market)
	if !v.yes.score(stakeOf(market, carol(), true)).Eq(carolScore) ||
		!v.yes.score(stakeOf(market, bob(), true)).Eq(bobScore) || !v.yes.exposure().Eq(yesL) {
		t.Fatal("the reads differ from the synced scores")
	}
}
