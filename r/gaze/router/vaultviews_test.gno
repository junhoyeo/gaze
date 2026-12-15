package router

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
)

// A deposit whose whole shares read zero is still recorded: the views report
// it, FinalizeMarket finalizes without waiting for it, and its owner can still
// withdraw it afterwards, which frees dust for a later finalize call
// (VAULT-SPEC D4, 6).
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

// The position views show no reward while the market trades, even with the
// budget funded. From the close on they show each provider's reward, also for
// a provider that already withdrew and before any transaction has frozen the
// budget, while IncentiveState still reports the unfrozen budget. Reading the
// views advances nothing, the settlement changes no shown amount, and a claim
// takes the reward out of the views (VAULT-SPEC 6, D6.3).
func TestViewsShowRewardsFromTheClose(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Reward views", 0)
	depositSide(cur, bob(), market, true, 1_000)
	depositSide(cur, carol(), market, true, 3_000)
	depositSide(cur, carol(), market, false, 2_000)
	fundBudget(cur, market, 6_000)
	passTime(600)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, true, 1_000, bob())
	passTime(300)
	_, _, claimable := PositionOf(market, bob())
	yesReward, _ := RewardOf(market, bob())
	if !claimable.IsZero() || !yesReward.IsZero() {
		t.Fatal("a reward showed while the market trades")
	}
	if active := GetUserActivePositions(bob(), 10); len(active) != 1 || active[0] != market {
		t.Fatal("the exited provider's market is not listed")
	}
	passTime(300)
	closeEarly(cur, market)

	// At 5000 YES averages 3,500 shares over the 1,200 s and NO 2,000:
	// YES gets 6,000 * 3,500 / 5,500 = 3,818. Bob holds 600,000 of the
	// 4,200,000 YES share-seconds, Carol the rest, and Carol all of NO.
	v := getVault(market)
	last := v.budgetClock.last
	frozen, _, _, _, unallocated := IncentiveState(market)
	if frozen || !unallocated.Eq(math.I64(6_000)) || !BudgetOf(market).Eq(math.I64(6_000)) {
		t.Fatal("IncentiveState or BudgetOf showed a preview as the allocation")
	}
	_, _, claimable = PositionOf(market, bob())
	yesReward, _ = RewardOf(market, bob())
	full := GetUserFullPosition(market, bob())
	if !claimable.Eq(math.I64(545)) || !yesReward.Eq(math.I64(545)) || !full.PendingYes.Eq(math.I64(545)) {
		t.Fatalf("Bob is shown %s before the freeze", claimable.String())
	}
	_, _, claimable = PositionOf(market, carol())
	eqUint(t, "Carol's claimable before the freeze", claimable, 3_272+2_182)
	if active := GetUserActivePositions(bob(), 10); len(active) != 1 || active[0] != market {
		t.Fatal("the exited provider's market is not listed after the close")
	}
	yesScore, _ := ScoreOf(market, bob())
	yesL, noL := ExposureOf(market)
	if !yesScore.Eq(shareSeconds(1_000, 600)) || !yesL.Eq(math.Add(shareSeconds(4_000, 600), shareSeconds(3_000, 600))) ||
		!noL.Eq(shareSeconds(2_000, 1_200)) || v.budgetClock.last != last || v.budgetClock.frozen ||
		v.yes.awarded || v.no.awarded {
		t.Fatal("the views read the wrong share-time or changed the vault")
	}

	SettleRebalanceBudget(cross(cur), market)
	_, _, yesPot, noPot, _ := IncentiveState(market)
	eqUint(t, "YES pot", yesPot, 3_818)
	eqUint(t, "NO pot", noPot, 2_182)
	_, _, claimable = PositionOf(market, bob())
	eqUint(t, "Bob's claimable after the freeze", claimable, 545)
	_, _, claimable = PositionOf(market, carol())
	eqUint(t, "Carol's claimable after the freeze", claimable, 3_272+2_182)
	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "Bob's claim", ClaimProceeds(cross(cur), market, bob()), 545)
	_, _, claimable = PositionOf(market, bob())
	if active := GetUserActivePositions(bob(), 10); len(active) != 0 || !claimable.IsZero() {
		t.Fatal("a collected reward is still shown")
	}
}

// Share-time counts as a position while its reward can be nonzero: any
// share-time while the market trades, since a budget funded later rewards it,
// and from the close on only share-time whose reward is nonzero and not yet
// realized, as the views preview it before a transaction freezes the budget.
// With an empty budget that reward is zero, so a provider who left holds
// nothing once the market closes (VAULT-SPEC D5).
func TestShareTimeCountsAsAPositionWhileItsRewardCanBeNonzero(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Position without a budget", 0)
	depositSide(cur, dave(), market, false, 500)
	passTime(300)
	testing.SetRealm(testing.NewUserRealm(dave()))
	ageDeposit(market, dave())
	WithdrawFromVault(cross(cur), market, false, 500, dave())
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
