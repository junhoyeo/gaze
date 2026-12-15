package router

import (
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
)

func assertAccountingSide(t *testing.T, label string, side VaultAccountingSide, sale, reward int64) {
	t.Helper()
	if !side.Complete || !side.SaleProceeds.Eq(math.I64(sale)) || !side.Rewards.Eq(math.I64(reward)) ||
		!side.Claimable.Eq(math.I64(sale+reward)) {
		t.Fatalf("%s: complete %v sale %s reward %s total %s", label, side.Complete,
			side.SaleProceeds.String(), side.Rewards.String(), side.Claimable.String())
	}
}

func TestVaultAccountingOrdinaryMarketWithoutVault(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	id, _ := pamm.CreateMarket(cross(cur), "Ordinary market accounting", alice(), Denom, nowUnix()+86400, false)
	a := VaultAccountingOf(id, bob())
	if !a.Complete || !a.Claimable.IsZero() || !a.SaleProceeds.IsZero() || !a.Rewards.IsZero() || !a.Yes.Complete || !a.No.Complete {
		t.Fatal("a market without a vault must have exact zero vault receivables")
	}
	view := FrontendVaultAccountingJSON(id, bob())
	if !strings.Contains(view, "\"accountingComplete\":true") ||
		!strings.Contains(view, "\"claimableRaw\":\"0\"") ||
		!strings.Contains(view, "\"unlockAt\":\"0\"") || !strings.Contains(view, "\"cooldownRemaining\":\"0\"") {
		t.Fatal("the zero vault accounting response was incomplete")
	}
}

// An explicit observer time must not project rewards from a later context
// clock. This holds stored state fixed; it does not assert that the pinned
// runtime can retrieve historical VM object bytes from an RPC height.
func TestVaultAccountingExplicitTimeIgnoresLaterContext(cur realm, t *testing.T) {
	resetRealm()
	id := bootstrapClosable(cur, t, "Historical vault accounting time", 1_000_000)
	depositSide(cur, bob(), id, true, 4_000)
	fundBudget(cur, id, 100_003)
	beforeClose := nowUnix()
	closeAt := pamm.GetMarket(id).Close
	clock := getVault(id).budgetClock.last
	passTime(closeAt - nowUnix() + 5)
	current := VaultAccountingOf(id, bob())
	if current.Rewards.IsZero() {
		t.Fatal("fixture did not expose the latest-header reward projection")
	}
	past := vaultAccountingAt(id, bob(), beforeClose)
	if !past.Complete || !past.Rewards.IsZero() || !past.Claimable.IsZero() {
		t.Fatal("latest query time projected a reward into the past")
	}
	view := FrontendVaultAccountingAtJSON(id, bob(), beforeClose)
	if !strings.Contains(view, "\"cooldownRemaining\":\"21600\"") ||
		!strings.Contains(view, "\"timeBasis\":\"explicit-block-time\"") {
		t.Fatal("historical cooldown used the latest header time")
	}
	closed := vaultAccountingAt(id, bob(), closeAt)
	if !closed.Rewards.Eq(current.Rewards) || !closed.Claimable.Eq(current.Claimable) || getVault(id).budgetClock.last != clock {
		t.Fatal("the historical close reward is not exact or the read changed state")
	}
}

// Hand-calculated sale proceeds and share-time rewards remain distinct when
// withdrawals move both into pending. The existing combined payout is exact.
func TestVaultAccountingSaleRewardAndRepeatedClaim(t *testing.T) {
	v := newVaultSide()
	a, b := newSideStake(), newSideStake()
	v.deposit(a, math.I64(100))
	v.deposit(b, math.I64(300))
	v.advance(10)
	v.sale(math.I64(100), math.I64(1000))
	v.advance(20)
	v.withdraw(a, math.I64(1000))
	v.advance(4)
	zeroAward := sideAward{pot: zero(), exposure: zero()}
	assertAccountingSide(t, "sale before award", v.accounting(a, zeroAward), 250, 0)
	v.award(math.I64(1090))
	award := sideAward{pot: v.pot.Clone(), exposure: v.exposure()}
	assertAccountingSide(t, "withdrawn depositor's reward", v.accounting(a, award), 250, 250)
	assertAccountingSide(t, "unrealized b", v.accounting(b, award), 750, 840)
	v.withdraw(b, math.I64(1000))
	assertAccountingSide(t, "realized b", v.accounting(b, award), 750, 840)
	if !b.pendingRewards.Eq(math.I64(840)) {
		t.Fatal("a withdrawal lost the reward's attribution")
	}
	v.claim(a)
	assertAccountingSide(t, "claimed a before payout", v.accounting(a, award), 250, 250)
	eqUint(t, "a payout", a.takePending(), 500)
	eqUint(t, "b payout", b.takePending(), 1590)
	v.claim(a)
	v.claim(b)
	assertAccountingSide(t, "a after repeated claim", v.accounting(a, award), 0, 0)
	assertAccountingSide(t, "b after repeated claim", v.accounting(b, award), 0, 0)
}

// Legacy pending money has no recoverable category information. It must
// remain unknown until paid, even if subsequent credits are attributable.
// A paid unknown amount never contaminates future rewards or sale proceeds.
func TestVaultAccountingLegacyPendingAndRecovery(t *testing.T) {
	v := newVaultSide()
	st := newSideStake()
	v.deposit(st, math.I64(100))
	v.advance(10)
	v.sale(math.I64(10), math.I64(100))
	v.claim(st)
	st.pendingRewards = nil // persisted pending from the earlier schema
	award := sideAward{pot: zero(), exposure: zero()}
	a := v.accounting(st, award)
	if a.Complete || !a.Claimable.Eq(math.I64(100)) ||
		!strings.Contains(vaultAccountingSideJSON(a), "\"saleProceedsRaw\":null") ||
		!strings.Contains(vaultAccountingSideJSON(a), "\"rewardsRaw\":null") {
		t.Fatal("an unattributed legacy amount was guessed")
	}
	eqUint(t, "legacy combined payout", st.takePending(), 100)
	v.sale(math.I64(10), math.I64(80))
	v.advance(5)
	v.award(math.I64(37))
	award = sideAward{pot: v.pot.Clone(), exposure: v.exposure()}
	before := v.accounting(st, award)
	if !before.Complete || before.Rewards.IsZero() || !math.Add(before.SaleProceeds, before.Rewards).Eq(before.Claimable) {
		t.Fatal("a cleared legacy stake did not resume exact attribution")
	}
	v.claim(st)
	after := v.accounting(st, award)
	if !after.Complete || !after.SaleProceeds.Eq(before.SaleProceeds) || !after.Rewards.Eq(before.Rewards) ||
		!st.takePending().Eq(before.Claimable) {
		t.Fatal("claim realization changed an attributed amount")
	}
}

// Product rescaling and sale dust follow the original gain calculation. The
// accounting split must not promote unowned rounding dust into a receivable.
func TestVaultAccountingRescaleRounding(t *testing.T) {
	v := newVaultSide()
	st := newSideStake()
	d := new(uint256.Uint).Lsh(uint256.One(), 62)
	v.deposit(st, d)
	v.sale(math.Sub(d, uint256.One()), math.I64(5))
	if v.scale != 2 {
		t.Fatal("fixture did not rescale twice")
	}
	award := sideAward{pot: zero(), exposure: zero()}
	assertAccountingSide(t, "floor-rounded sale", v.accounting(st, award), 4, 0)
	v.claim(st)
	eqUint(t, "payout excludes rounding dust", st.takePending(), 4)
	assertAccountingSide(t, "no repeated dust payout", v.accounting(st, award), 0, 0)
}

func TestVaultAccountingPublicViewsAndRecipient(cur realm, t *testing.T) {
	market := previewMarket(cur, t, "Exact vault current receivables")
	v := getVault(market)
	last := v.budgetClock.last
	for _, who := range []address{bob(), carol(), dave()} {
		a := VaultAccountingOf(market, who)
		_, _, total := PositionOf(market, who)
		if !a.Complete || !a.Claimable.Eq(total) || !math.Add(a.SaleProceeds, a.Rewards).Eq(total) ||
			!math.Add(a.Yes.Claimable, a.No.Claimable).Eq(total) || a.Rewards.IsZero() {
			t.Fatal("the exact categories do not reconcile with the existing public claim amount")
		}
		for _, view := range []string{FrontendPositionJSON(market, who), FrontendVaultAccountingJSON(market, who)} {
			if !strings.Contains(view, "\"accountingComplete\":true") ||
				!strings.Contains(view, "\"saleProceedsRaw\":\""+a.SaleProceeds.String()+"\"") ||
				!strings.Contains(view, "\"rewardsRaw\":\""+a.Rewards.String()+"\"") {
				t.Fatal("the browser response changed the exact category amounts")
			}
		}
	}
	if v.budgetClock.frozen || v.budgetClock.last != last || v.yes.awarded || v.no.awarded {
		t.Fatal("an accounting read changed the budget or award")
	}
	before := VaultAccountingOf(market, carol())
	testing.SetRealm(testing.NewUserRealm(carol()))
	ageDeposit(market, carol())
	WithdrawFromVault(cross(cur), market, true, 1<<62, carol())
	after := VaultAccountingOf(market, carol())
	if !after.SaleProceeds.Eq(before.SaleProceeds) || !after.Rewards.Eq(before.Rewards) {
		t.Fatal("withdrawing and realizing a reward changed its category")
	}
	coins := coinBalanceOf(dave())
	paid := ClaimProceeds(cross(cur), market, dave())
	if !paid.Eq(before.Claimable) || coinBalanceOf(dave())-coins != math.ToInt64(paid) {
		t.Fatal("the recipient did not receive the quoted combined payout")
	}
	cleared := VaultAccountingOf(market, carol())
	if !cleared.Complete || !cleared.Claimable.IsZero() || !cleared.SaleProceeds.IsZero() || !cleared.Rewards.IsZero() {
		t.Fatal("paid amounts remain visible")
	}
	// One unclassified old side makes the combined breakdown unavailable,
	// while preserving both the exact total and the known side's breakdown.
	old := getPositionIfAny(market, bob())
	old.yes.pendingRewards = nil
	legacy := VaultAccountingOf(market, bob())
	if legacy.Complete || legacy.Yes.Complete || !legacy.No.Complete || legacy.Claimable.IsZero() {
		t.Fatal("legacy attribution did not stay scoped to the unknown side")
	}
	view := FrontendPositionJSON(market, bob())
	if !strings.Contains(view, "\"accountingComplete\":false") ||
		!strings.Contains(view, "\"saleProceedsRaw\":null") || !strings.Contains(view, "\"rewardsRaw\":null") ||
		!strings.Contains(view, "legacy_pending_collateral_not_attributed") {
		t.Fatal("the browser received a guessed legacy breakdown")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	if paid := ClaimProceeds(cross(cur), market, bob()); !paid.Eq(legacy.Claimable) {
		t.Fatal("legacy metadata changed the existing combined payout")
	}
	if after := VaultAccountingOf(market, bob()); !after.Complete || !after.Claimable.IsZero() {
		t.Fatal("claiming the legacy amount did not clear unknown attribution")
	}
	checkVaultBooks(t, market, "attributed payout")
}
