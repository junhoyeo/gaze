package router

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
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
	WithdrawFromVault(cross(cur), market, isYes, 1<<62, who)
}

func TestFinalizeSendsCollateralDustAndKeepsPendingClaimable(cur realm, t *testing.T) {
	resetRealm()
	market := pricedClosable(cur, t, "Finalize collateral dust")
	useTestTreasury()

	// Three providers with sizes that do not divide the sale proceeds.
	depositSide(cur, bob(), market, false, 100_001)
	depositSide(cur, carol(), market, false, 33_333)
	depositSide(cur, dave(), market, true, 77_777)
	depositSide(cur, bob(), market, true, 1_234)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(25_253)
	Buy(cross(cur), market, false, 25_253, 0, alice())
	fundRouter(13_331)
	Buy(cross(cur), market, true, 13_331, 0, alice())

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
// while the market trades, and the market is then resolved with the outcome.
var clearedMarket = func(cur realm, t *testing.T, desc string, outcome bool) string {
	resetRealm()
	market := pricedClosable(cur, t, desc)
	useTestTreasury()
	depositSide(cur, bob(), market, true, 7)
	depositSide(cur, carol(), market, true, 3)
	buyFromVault(cur, market, true, math.I64(3))
	for _, who := range []address{alice(), bob(), carol()} {
		exitEverything(cur, t, market, who)
	}
	v := getVault(market)
	if v.yes.total.IsZero() || v.yes.unowned.Lt(sideFine()) {
		t.Fatalf("the YES side holds %s shares and U %s", v.yes.total.String(), v.yes.unowned.String())
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(1_000)
	FundBudget(cross(cur), market, 1_000)
	testing.SetOriginSend(chain.NewCoins())
	pamm.CloseMarket(cross(cur), market)
	pamm.Resolve(cross(cur), market, outcome)
	return market
}

// Redemption takes at most floor(U / F) winning shares and lowers D and U by
// the same whole shares, leaving the owned inventory as it was; losing shares
// stay. RedeemVaultWinningShares leaves the budget, which only FinalizeMarket
// sends to the treasury (VAULT-SPEC D4, 3.7).
// sideBooks is package-level because gno v1.8.1 cannot preprocess a type
// declaration inside a nested loop body.
type sideBooks struct{ d, u, owned *uint256.Uint }

func TestRedemptionTakesOnlyOwnerlessWinningShares(cur realm, t *testing.T) {
	defer keepTreasury()()
	for _, outcome := range []bool{true, false} {
		for _, redeem := range []bool{false, true} {
			market := clearedMarket(cur, t, "Cleared side "+boolString(outcome)+" "+boolString(redeem), outcome)
			v := getVault(market)
			before := map[bool]sideBooks{}
			for _, isYes := range []bool{true, false} {
				s := v.side(isYes)
				before[isYes] = sideBooks{s.total.Clone(), s.unowned.Clone(), s.owned()}
			}
			testing.SetRealm(testing.NewUserRealm(alice()))
			if redeem {
				RedeemVaultWinningShares(cross(cur), market)
			} else {
				FinalizeMarket(cross(cur), market)
			}
			for _, isYes := range []bool{true, false} {
				s, b := v.side(isYes), before[isYes]
				burned := zero()
				if isYes == outcome {
					burned = math.Div(b.u, sideFine())
				}
				if !s.total.Eq(math.Sub(b.d, burned)) || !s.unowned.Eq(math.Sub(b.u, math.Mul(burned, sideFine()))) ||
					!s.owned().Eq(b.owned) {
					t.Fatalf("outcome %v, redeem %v, YES %v: D %s, U %s", outcome, redeem, isYes,
						s.total.String(), s.unowned.String())
				}
			}
			kept := int64(0)
			if redeem {
				kept = 1_000
			}
			eqUint(t, "budget kept for the treasury", BudgetOf(market), kept)
			checkVaultBooks(t, market, "after the redemption")
			// A repeat redeems nothing more; FinalizeMarket then takes the budget.
			if payout := RedeemVaultWinningShares(cross(cur), market); !payout.IsZero() {
				t.Fatalf("a repeat redemption paid %s", payout.String())
			}
			FinalizeMarket(cross(cur), market)
			eqUint(t, "budget after the final sweep", BudgetOf(market), 0)
			checkVaultBooks(t, market, "after the final sweep")
		}
	}
}

// payout is what a provider took out of a market: shares of each side and
// collateral.
type exitPayout struct {
	yes, no, collateral int64
}

// exitAndClaim withdraws both sides of a provider and claims whatever its
// position holds, also when only a zero reward is left to account for.
var exitAndClaim = func(cur realm, t *testing.T, market string, who address) exitPayout {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	out := exitPayout{}
	for _, isYes := range []bool{true, false} {
		if !stakeOf(market, who, isYes).amount.IsZero() {
			got, _ := WithdrawFromVault(cross(cur), market, isYes, 1<<62, who)
			if isYes {
				out.yes = math.ToInt64(got)
			} else {
				out.no = math.ToInt64(got)
			}
			checkVaultBooks(t, market, "exit withdrawal")
		}
	}
	p := getPositionIfAny(market, who)
	if p != nil && (!p.yes.pending.IsZero() || !p.no.pending.IsZero() || p.yes.participates() || p.no.participates() ||
		!getVault(market).yes.gain(p.yes).IsZero() || !getVault(market).no.gain(p.no).IsZero()) {
		out.collateral = math.ToInt64(ClaimProceeds(cross(cur), market, who))
		checkVaultBooks(t, market, "exit claim")
	}
	return out
}

// checkRewards fails unless each side's pot reconciles: the rewards moved to
// pending plus the unrealized rewards plus the part released to the treasury
// are at most the pot, and the counted participants are the stakes that still
// participate (invariantOk).
func checkRewards(t *testing.T, market string, step string) {
	t.Helper()
	if !invariantOk(market) {
		t.Fatalf("%s: the vault books are inconsistent", step)
	}
	v := getVault(market)
	for _, isYes := range []bool{true, false} {
		s := v.side(isYes)
		unrealized := zero()
		positions.Iterate(market+"/", market+"0", func(_ string, value any) bool {
			unrealized = math.Add(unrealized, s.reward(value.(*Position).stake(isYes)))
			return false
		})
		if math.Add(math.Add(s.credited, s.released), unrealized).Gt(s.pot) ||
			!math.Add(math.Add(s.credited, s.released), s.budgetRemaining()).Eq(s.pot) {
			t.Fatalf("%s: pot %s, credited %s, released %s, unrealized %s", step, s.pot.String(),
				s.credited.String(), s.released.String(), unrealized.String())
		}
	}
}

// finalizeRun runs a market with sales and a budget to its resolution. Bob and
// Carol hold YES and NO deposits, and a buyer takes YES shares from the vault.
// With early set, FinalizeMarket runs while every provider is inactive and
// again after they exit; otherwise it runs once, after they exit. It returns
// what each provider took out, what the treasury received and the number of
// finalize calls that paid.
var finalizeRun = func(cur realm, t *testing.T, outcome, early bool) ([]exitPayout, int64, int) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Finalize run "+boolString(outcome)+" "+boolString(early), 1_000_000)
	useTestTreasury()
	warmUp()
	depositSide(cur, bob(), market, true, 7_001)
	depositSide(cur, carol(), market, true, 2_999)
	depositSide(cur, bob(), market, false, 4_000)
	depositSide(cur, carol(), market, false, 6_000)
	fundBudget(cur, market, 1_000_003)
	passTime(1_800)
	buyFromVault(cur, market, true, math.I64(3_333))
	passTime(1_800)
	closeEarly(cur, market)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, outcome)
	before := coinBalanceOf(treasuryAddr())
	paid := 0
	finalize := func() {
		testing.SetRealm(testing.NewUserRealm(alice()))
		if !FinalizeMarket(cross(cur), market).IsZero() {
			paid++
		}
		checkVaultBooks(t, market, "finalize")
		checkRewards(t, market, "finalize")
	}
	v := getVault(market)
	if early {
		finalize()
		if !IsFinalized(market) || v.yes.participants != 2 || v.no.participants != 2 {
			t.Fatalf("finalized %v with %d and %d participants", IsFinalized(market), v.yes.participants,
				v.no.participants)
		}
		// The inactive providers' rights stay: their deposits, sale gains and
		// rewards, and the pots' remainders.
		if !v.yes.residual().IsZero() || v.yes.budgetRemaining().IsZero() || v.yes.collateral.IsZero() {
			t.Fatal("the finalization took value the providers still own")
		}
		finalize()
	}
	outs := []exitPayout{}
	for _, who := range []address{bob(), carol(), alice()} {
		outs = append(outs, exitAndClaim(cur, t, market, who))
		checkRewards(t, market, "exit")
	}
	if v.yes.participants != 0 || v.no.participants != 0 || v.yes.deposits != 0 || v.no.deposits != 0 {
		t.Fatal("a participant or a deposit remains after every provider left")
	}
	finalize()
	finalize()
	if routerBalance() != 0 {
		t.Fatalf("the router kept %d", routerBalance())
	}
	return outs, coinBalanceOf(treasuryAddr()) - before, paid
}

// With either outcome, FinalizeMarket completes while every provider is still
// inactive, and the providers then withdraw and claim exactly what they get
// when it runs last; the treasury receives the same total, and repeated calls
// send nothing twice (VAULT-SPEC D4, section 7).
func TestFinalizeWithInactiveOwnersMatchesALateFinalize(cur realm, t *testing.T) {
	defer keepTreasury()()
	for _, outcome := range []bool{true, false} {
		late, lateTreasury, latePaid := finalizeRun(cur, t, outcome, false)
		early, earlyTreasury, earlyPaid := finalizeRun(cur, t, outcome, true)
		t.Logf("outcome %v: providers %v, treasury %d (late), %d (early)", outcome, late, lateTreasury, earlyTreasury)
		for i := range late {
			if late[i] != early[i] {
				t.Fatalf("outcome %v, provider %d: %v when finalized last, %v when finalized first", outcome, i,
					late[i], early[i])
			}
		}
		if lateTreasury != earlyTreasury || latePaid > 1 || earlyPaid > 1 {
			t.Fatalf("treasury %d and %d, paying calls %d and %d", lateTreasury, earlyTreasury, latePaid, earlyPaid)
		}
		if late[0].collateral == 0 || late[1].collateral == 0 {
			t.Fatal("the providers collected nothing")
		}
	}
}

// A provider who withdrew before the close keeps its share-time: its reward
// is due once the budget freezes, a single claim collects both sides, and the
// remainder of a pot reaches the treasury only after every participant has
// realized its part, the last of them after the finalization (VAULT-SPEC D5,
// D6.5).
func TestExitedProviderCollectsTheBudgetAfterTheClose(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	useTestTreasury()
	market := bootstrapClosable(cur, t, "Exited provider", 0)
	depositSide(cur, bob(), market, true, 1_000)
	depositSide(cur, bob(), market, false, 500)
	depositSide(cur, carol(), market, true, 1_000)
	depositSide(cur, dave(), market, false, 1_500)
	fundBudget(cur, market, 10_000)
	passTime(600)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, true, 1_000, bob())
	WithdrawFromVault(cross(cur), market, false, 500, bob())
	p := getPositionIfAny(market, bob())
	if !p.hasPosition(market) || HasYesDeposit(market, bob()) || HasNoDeposit(market, bob()) {
		t.Fatal("the exited provider's share-time does not count as a position")
	}
	passTime(600)
	closeEarly(cur, market)
	// From the close on the views show Bob's reward on both sides, before any
	// transaction freezes the budget.
	if _, _, c := PositionOf(market, bob()); !c.Eq(math.I64(2_307)) || !p.hasPosition(market) {
		t.Fatal("the reward is not shown at the close")
	}
	// Carol's withdrawal after the close freezes the budget. Over the 1,200 s
	// YES averages 1,500 shares (2,000 for 600 s, then 1,000) and NO 1,750
	// (2,000, then 1,500); at 5000 YES gets 10,000 * 1,500 / 3,250.
	testing.SetRealm(testing.NewUserRealm(carol()))
	ageDeposit(market, carol())
	WithdrawFromVault(cross(cur), market, true, 1_000, carol())
	frozen, _, yesPot, noPot, _ := IncentiveState(market)
	if !frozen || !yesPot.Eq(math.I64(4_615)) || !noPot.Eq(math.I64(5_385)) {
		t.Fatalf("pots %s and %s", yesPot.String(), noPot.String())
	}
	yesReward, noReward := RewardOf(market, bob())
	// Bob: 600,000 of 1,800,000 YES share-seconds and 300,000 of 2,100,000 NO.
	eqUint(t, "Bob's YES reward", yesReward, 1_538)
	eqUint(t, "Bob's NO reward", noReward, 769)
	if _, _, c := PositionOf(market, bob()); !c.Eq(math.I64(2_307)) || !p.hasPosition(market) {
		t.Fatal("the frozen reward is not in the position view")
	}
	v := getVault(market)
	if v.yes.participants != 1 || v.no.participants != 2 {
		t.Fatalf("participants %d and %d", v.yes.participants, v.no.participants)
	}
	checkRewards(t, market, "freeze")

	// Dave stays inactive through the finalization: the NO pot's remainder
	// stays with the side, the YES pot's remainder waits for Bob.
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, true)
	FinalizeMarket(cross(cur), market)
	if !v.yes.released.IsZero() || !v.no.released.IsZero() {
		t.Fatal("a pot's remainder left while a participant had not realized its part")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	if paid := ClaimProceeds(cross(cur), market, bob()); !paid.Eq(math.I64(2_307)) {
		t.Fatalf("Bob claimed %s", paid.String())
	}
	if p.hasPosition(market) || v.yes.participants != 0 || v.no.participants != 1 {
		t.Fatal("the mixed claim did not account for both sides")
	}
	checkRewards(t, market, "mixed claim")
	before := coinBalanceOf(treasuryAddr())
	testing.SetRealm(testing.NewUserRealm(alice()))
	FinalizeMarket(cross(cur), market)
	// The YES pot paid 1,538 + 3,076 and its remainder of 1 is now proven.
	if got := coinBalanceOf(treasuryAddr()) - before; got != 1 || !v.yes.released.Eq(math.I64(1)) {
		t.Fatalf("treasury received %d", got)
	}
	testing.SetRealm(testing.NewUserRealm(dave()))
	ageDeposit(market, dave())
	_, earned := WithdrawFromVault(cross(cur), market, false, 1_500, dave())
	eqUint(t, "Dave's NO reward", earned, 4_615)
	ClaimProceeds(cross(cur), market, dave())
	before = coinBalanceOf(treasuryAddr())
	testing.SetRealm(testing.NewUserRealm(alice()))
	FinalizeMarket(cross(cur), market)
	if got := coinBalanceOf(treasuryAddr()) - before; got != 1 || v.no.participants != 0 {
		t.Fatalf("treasury received %d of the NO remainder", got)
	}
	checkRewards(t, market, "final sweep")
	checkVaultBooks(t, market, "final sweep")
	// Carol's reward moved to her pending collateral at her withdrawal.
	testing.SetRealm(testing.NewUserRealm(carol()))
	eqUint(t, "Carol's claim", ClaimProceeds(cross(cur), market, carol()), 3_076)
	if routerBalance() != 0 {
		t.Fatalf("the router kept %d", routerBalance())
	}
}
