package router

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
)

// previewMarket runs a market to its early close. Bob supplies YES and NO and
// withdraws both before the close, Carol supplies YES and stays, a buyer takes
// YES shares from the vault, Dave supplies NO late enough that his cooldown
// runs past the close, and Alice funds the budget. No transaction after the
// close has frozen the budget yet.
var previewMarket = func(cur realm, t *testing.T, desc string) string {
	resetRealm()
	market := bootstrapClosable(cur, t, desc, 1_000_000)
	warmUp()
	depositSide(cur, bob(), market, true, 4_000)
	depositSide(cur, bob(), market, false, 2_000)
	depositSide(cur, carol(), market, true, 6_000)
	fundBudget(cur, market, 1_000_003)
	passTime(1_800)
	buyFromVault(cur, market, true, math.I64(2_500))
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, true, 1<<62, bob())
	WithdrawFromVault(cross(cur), market, false, 1<<62, bob())
	passTime(1_800)
	depositSide(cur, dave(), market, false, 3_000)
	passTime(600)
	closeEarly(cur, market)
	return market
}

// shownTo returns the collateral the position views show a provider can claim,
// after checking that PositionOf, GetUserFullPosition, GetUserPositionsBatch
// and RewardOf agree.
func shownTo(t *testing.T, market string, who address) int64 {
	t.Helper()
	_, _, claimable := PositionOf(market, who)
	full := GetUserFullPosition(market, who)
	batch := GetUserPositionsBatch([]string{market}, who)
	yesReward, noReward := RewardOf(market, who)
	if !full.Claimable.Eq(claimable) || !math.Add(full.PendingYes, full.PendingNo).Eq(claimable) ||
		len(batch) != 1 || !batch[0].Claimable.Eq(claimable) || math.Add(yesReward, noReward).Gt(claimable) {
		t.Fatal("the position views disagree")
	}
	return math.ToInt64(claimable)
}

// collect has a provider withdraw what it still holds and claim, checking that
// the views show the same amount after the withdrawal, and returns the
// collateral the claim paid.
var collect = func(cur realm, t *testing.T, market string, who address, shown int64) int64 {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	for _, isYes := range []bool{true, false} {
		if !stakeOf(market, who, isYes).amount.IsZero() {
			WithdrawFromVault(cross(cur), market, isYes, 1<<62, who)
			if got := shownTo(t, market, who); got != shown {
				t.Fatalf("shown %d after the withdrawal, %d before", got, shown)
			}
		}
	}
	paid := math.ToInt64(ClaimProceeds(cross(cur), market, who))
	checkVaultBooks(t, market, "collect")
	return paid
}

// finishPreview resolves a market whose providers have collected, makes sure
// Alice, whose buy may have minted a deposit, collects too, and finalizes it:
// the treasury receives exactly the collateral the router still holds for the
// market, and a second finalization sends nothing.
var finishPreview = func(cur realm, t *testing.T, market string) {
	t.Helper()
	if p := getPositionIfAny(market, alice()); p != nil && (!p.yes.amount.IsZero() || !p.no.amount.IsZero() ||
		p.yes.participates() || p.no.participates()) {
		ageDeposit(market, alice())
		_, _, shown := PositionOf(market, alice())
		if paid := collect(cur, t, market, alice(), math.ToInt64(shown)); paid != math.ToInt64(shown) {
			t.Fatalf("Alice was shown %s and collected %d", shown.String(), paid)
		}
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, true)
	held := routerBalance()
	before := coinBalanceOf(treasuryAddr())
	total := FinalizeMarket(cross(cur), market)
	got := coinBalanceOf(treasuryAddr()) - before
	if routerBalance() != 0 || got != math.ToInt64(total) || got < held {
		t.Fatalf("the router held %d and keeps %d; the treasury received %d of %s", held, routerBalance(), got,
			total.String())
	}
	if !FinalizeMarket(cross(cur), market).IsZero() || coinBalanceOf(treasuryAddr())-before != got {
		t.Fatal("a second finalization sent more")
	}
	checkVaultBooks(t, market, "finalized")
}

// From the close on, the position views show each provider's reward before
// any transaction freezes the budget, from the split, L and scores the freeze
// uses, while IncentiveState and BudgetOf still show the unfrozen budget, and
// reading writes nothing. A cooldown postpones a claim, not its amount. Every
// provider collects exactly the amount shown at the close, whether an explicit
// settlement, a claim or a withdrawal freezes the budget first, and nothing is
// shown twice after it is collected. Each run ends finalized, with the rest
// at the treasury (VAULT-SPEC 6, D4, D6.5).
func TestRewardPreviewFromTheClose(cur realm, t *testing.T) {
	defer keepTreasury()()
	providers := []address{bob(), carol(), dave()}
	var firstRun []int64
	for _, freeze := range []string{"settlement", "claim", "withdrawal"} {
		market := previewMarket(cur, t, "Reward preview "+freeze)
		useTestTreasury()
		v := getVault(market)
		last := v.budgetClock.last
		shown := []int64{}
		for _, who := range providers {
			shown = append(shown, shownTo(t, market, who))
		}
		frozen, _, yesPot, noPot, unallocated := IncentiveState(market)
		if frozen || !yesPot.IsZero() || !noPot.IsZero() || !unallocated.Eq(math.I64(1_000_003)) ||
			!BudgetOf(market).Eq(math.I64(1_000_003)) {
			t.Fatal("IncentiveState or BudgetOf showed a preview as the allocation")
		}
		if v.budgetClock.frozen || v.budgetClock.last != last || v.yes.awarded || v.no.awarded {
			t.Fatal("a read changed the budget")
		}
		// Bob left before the close and keeps his reward on both sides.
		yesReward, noReward := RewardOf(market, bob())
		if yesReward.IsZero() || noReward.IsZero() || HasYesDeposit(market, bob()) || HasNoDeposit(market, bob()) ||
			!getPositionIfAny(market, bob()).hasPosition(market) {
			t.Fatal("the provider that left shows no reward")
		}
		// Dave's cooldown runs past the close. It postpones his claim.
		testing.SetRealm(testing.NewUserRealm(dave()))
		mustAbort(t, "claim during the cooldown", func() {
			ClaimProceeds(cross(cur), market, dave())
		})
		passTime(21_600)
		for i, who := range providers {
			if shownTo(t, market, who) != shown[i] {
				t.Fatal("the shown amount changed while the cooldown ran")
			}
		}
		order := providers
		switch freeze {
		case "settlement":
			testing.SetRealm(testing.NewUserRealm(alice()))
			if allocated, _ := SettleRebalanceBudget(cross(cur), market); !allocated.Eq(math.I64(1_000_003)) {
				t.Fatalf("allocated %s", allocated.String())
			}
			for i, who := range providers {
				if shownTo(t, market, who) != shown[i] {
					t.Fatal("the settlement changed a shown amount")
				}
			}
		case "withdrawal":
			order = []address{carol(), bob(), dave()}
		}
		paid := map[address]int64{}
		for _, who := range order {
			i := 0
			for providers[i] != who {
				i++
			}
			paid[who] = collect(cur, t, market, who, shown[i])
			if shownTo(t, market, who) != 0 {
				t.Fatal("a collected reward is still shown")
			}
		}
		for i, who := range providers {
			if paid[who] != shown[i] {
				t.Fatalf("%s: provider %d was shown %d and collected %d", freeze, i, shown[i], paid[who])
			}
		}
		t.Logf("%s first: shown and collected %v", freeze, shown)
		finishPreview(cur, t, market)
		if firstRun == nil {
			firstRun = shown
		}
		for i := range shown {
			if shown[i] != firstRun[i] {
				t.Fatal("the runs showed different amounts")
			}
		}
	}
}
