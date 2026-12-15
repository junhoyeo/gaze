package router

import (
	"chain"
	"testing"

	poolmath "gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// balancesOf returns the coins and the shares of both sides that each account
// holds.
func balancesOf(market string, accounts []address) []payout {
	out := []payout{}
	for _, who := range accounts {
		out = append(out, payoutOf(market, who))
	}
	return out
}

// checkMoved fails unless each account's holdings changed since before by its
// entry in want, and every account without an entry kept what it held.
func checkMoved(t *testing.T, step, market string, accounts []address, before []payout,
	want map[address]payout) {
	t.Helper()
	for i, who := range accounts {
		if got := payoutOf(market, who).minus(before[i]); got != want[who] {
			t.Fatalf("%s: account %d moved %v, want %v", step, i, got, want[who])
		}
	}
}

// One vault position from its deposit to its removal, with a separate account
// in every role (VAULT-SPEC D4, D5, D6.5, D8). The resolver creates, seeds and
// funds the market, then closes and resolves it. A buyer pays for a vault fill.
// The owner is the only depositor. It sends the shares it withdraws and the
// collateral it claims to two other accounts. The treasury is a sixth account.
// After each step the test compares the coins and shares of the router and of
// the six accounts. Only the accounts that the step names change, by the
// amounts the call, its quote or the views give beforehand. A payment is the
// coins of a MsgCall, which the chain credits to the router (pay), so the
// payer's own test balance does not change. The test clock moves in 5-second
// blocks. The deposit, the budget and the AMM buy land in the bootstrap block.
// The vault fill, the close, the resolution and the finalization land 1,800 s
// later, in the first block with a ready pool window. The owner collects when
// its 6-hour cooldown from the deposit ends. Every unit belongs to the owner,
// so the finalization sends the treasury nothing and leaves the position as it
// was. Only the owner's last claim removes the record, and nothing is paid
// twice.
func TestCollectedPositionFlowWithSeparateAccounts(cur realm, t *testing.T) {
	defer keepTreasury()()
	resetRealm()
	resolver := testutils.TestAddress("resolver")
	owner := testutils.TestAddress("owner")
	buyer := testutils.TestAddress("buyer")
	withdrawTo := testutils.TestAddress("withdrawal recipient")
	claimTo := testutils.TestAddress("claim recipient")
	treasuryTo := testutils.TestAddress("treasury")
	testing.SetRealm(testing.NewUserRealm(Treasury()))
	SetTreasury(cross(cur), treasuryTo)

	// A pool of 1,000,000 shares per side at fee tier 30, in a market that
	// closes in three days and that its resolver may close early.
	pay(cur, resolver, 1_000_000)
	market, _ := BootstrapMarket(cross(cur), "Collection flow", resolver, nowUnix()+3*86400, true, "30",
		1_000_000, resolver)
	// The router and the six accounts, numbered from 0 in the failure messages.
	accounts := []address{routerAddr(), resolver, owner, buyer, withdrawTo, claimTo, treasuryTo}

	// The owner keeps 100,000 NO and deposits 100,000 YES. The scheduled close
	// is three days away, so the deposit sets the normal cooldown.
	before := balancesOf(market, accounts)
	pay(cur, owner, 100_000)
	MintAndVault(cross(cur), market, 100_000, false, owner)
	depositedAt := nowUnix()
	checkMoved(t, "deposit", market, accounts, before, map[address]payout{
		routerAddr(): {yes: 100_000}, owner: {no: 100_000}})
	if WithdrawCooldownRemaining(market, owner) != WithdrawCooldown {
		t.Fatal("the deposit did not set the normal cooldown")
	}
	before = balancesOf(market, accounts)
	pay(cur, resolver, 90_000)
	FundBudget(cross(cur), market, 90_000)
	checkMoved(t, "budget", market, accounts, before, map[address]payout{routerAddr(): {coins: 90_000}})

	// The pool's window is not ready yet, so the vault offers nothing and a
	// paid buy of 50,000 YES goes to the AMM.
	ammQuote := QuoteBootstrapBuy(market, true, math.I64(50_000))
	if ammQuote.Source != "amm" {
		t.Fatalf("the first buy is quoted from %s", ammQuote.Source)
	}
	before = balancesOf(market, accounts)
	pay(cur, buyer, 50_000)
	bought, source := Buy(cross(cur), market, true, 50_000, math.ToInt64(ammQuote.Shares), buyer)
	if source != "amm" || !bought.Eq(ammQuote.Shares) {
		t.Fatalf("the first buy took %s from %s", bought.String(), source)
	}
	checkMoved(t, "AMM buy", market, accounts, before, map[address]payout{buyer: {yes: math.ToInt64(bought)}})

	// With the window ready the vault sells YES at its offer, and the buyer
	// pays the invoice of 50,000 shares at that price.
	passTime(poolmath.WindowSeconds)
	offer := GetLiquidityBreakdown(market, true).EffectiveBps
	invoice := invoiceFor(math.I64(50_000), offer)
	quote := QuoteBootstrapBuy(market, true, invoice)
	if quote.Source != "otc" || !quote.VaultShares.Eq(math.I64(50_000)) || !quote.VaultUsed.Eq(invoice) {
		t.Fatalf("%s pays for %s vault shares from %s", invoice.String(), quote.VaultShares.String(), quote.Source)
	}
	before = balancesOf(market, accounts)
	pay(cur, buyer, math.ToInt64(invoice))
	bought, source = Buy(cross(cur), market, true, math.ToInt64(invoice), 50_000, buyer)
	testing.SetOriginSend(chain.NewCoins())
	if source != "otc" || !bought.Eq(math.I64(50_000)) {
		t.Fatalf("the vault buy took %s from %s", bought.String(), source)
	}
	checkMoved(t, "vault fill", market, accounts, before, map[address]payout{
		routerAddr(): {coins: math.ToInt64(invoice), yes: -50_000}, buyer: {yes: 50_000}})

	// The resolver closes the market in the same block and resolves YES. The
	// owner's claim is the buyer's payment to the vault and the whole budget,
	// which the views show before anything freezes the budget.
	testing.SetRealm(testing.NewUserRealm(resolver))
	pamm.CloseMarket(cross(cur), market)
	pamm.Resolve(cross(cur), market, true)
	units, _, shown := PositionOf(market, owner)
	reward, _ := RewardOf(market, owner)
	if !units.Eq(math.I64(50_000)) || !reward.Eq(math.I64(90_000)) || !shown.Eq(math.Add(invoice, reward)) ||
		!HasUnrealizedReward(market, owner) {
		t.Fatalf("the owner is shown %s YES and %s, reward %s", units.String(), shown.String(), reward.String())
	}

	// The finalization comes while the owner has collected nothing. It sends
	// the treasury nothing and leaves the owner's position as it was.
	before = balancesOf(market, accounts)
	if total := FinalizeMarket(cross(cur), market); !total.IsZero() || !IsFinalized(market) {
		t.Fatalf("the finalization sent %s", total.String())
	}
	checkMoved(t, "finalization", market, accounts, before, nil)
	if y, n, c := PositionOf(market, owner); !y.Eq(units) || !n.IsZero() || !c.Eq(shown) ||
		!HasUnrealizedReward(market, owner) {
		t.Fatal("the finalization changed the owner's position")
	}
	checkVaultBooks(t, market, "finalization")

	// The cooldown still ends 6 hours after the deposit; the early close did
	// not change it. One block before its end the owner can neither withdraw
	// nor claim.
	left := WithdrawCooldownRemaining(market, owner)
	if left != depositedAt+WithdrawCooldown-nowUnix() {
		t.Fatalf("%d s of the cooldown are left at the close", left)
	}
	passTime(left - 5)
	testing.SetRealm(testing.NewUserRealm(owner))
	mustAbortWith(t, "withdrawal before the cooldown ends", "WITHDRAWAL_TOO_SOON", func() {
		WithdrawFromVault(cross(cur), market, true, 50_000, withdrawTo)
	})
	mustAbortWith(t, "claim before the cooldown ends", "WITHDRAWAL_TOO_SOON", func() {
		ClaimProceeds(cross(cur), market, claimTo)
	})
	passTime(5)

	// The withdrawal sends the remaining YES to the withdrawal recipient. The
	// collateral it settles stays the owner's, and so does the record.
	previewYes, previewNo := PreviewVaultWithdrawal(market, owner, true, units)
	before = balancesOf(market, accounts)
	testing.SetRealm(testing.NewUserRealm(owner))
	out, earned := WithdrawFromVault(cross(cur), market, true, math.ToInt64(units), withdrawTo)
	if !out.Eq(previewYes) || !previewNo.IsZero() || !earned.Eq(shown) {
		t.Fatalf("withdrew %s YES of %s previewed and settled %s", out.String(), previewYes.String(),
			earned.String())
	}
	checkMoved(t, "withdrawal", market, accounts, before, map[address]payout{
		routerAddr(): {yes: -50_000}, withdrawTo: {yes: 50_000}})
	if _, _, c := PositionOf(market, owner); !c.Eq(shown) || positions.Size() != 1 ||
		getPositionIfAny(market, owner) == nil || HasUnrealizedReward(market, owner) {
		t.Fatal("the withdrawal moved the owner's collateral or record")
	}

	// The claim pays the claim recipient what the owner was shown at the
	// close, and only now is the owner's record removed.
	before = balancesOf(market, accounts)
	testing.SetRealm(testing.NewUserRealm(owner))
	if paid := ClaimProceeds(cross(cur), market, claimTo); !paid.Eq(shown) {
		t.Fatalf("the claim paid %s of %s shown", paid.String(), shown.String())
	}
	checkMoved(t, "claim", market, accounts, before, map[address]payout{
		routerAddr(): {coins: -math.ToInt64(shown)}, claimTo: {coins: math.ToInt64(shown)}})
	readsAbsent(cur, t, market, owner)

	// Nothing is paid twice: a repeated finalization sends nothing, and the
	// router holds no collateral, shares or record for the market. The YES of
	// the buyer and of the withdrawal recipient stay backed one to one.
	before = balancesOf(market, accounts)
	testing.SetRealm(testing.NewUserRealm(resolver))
	if total := FinalizeMarket(cross(cur), market); !total.IsZero() {
		t.Fatalf("a repeated finalization sent %s", total.String())
	}
	checkMoved(t, "repeated finalization", market, accounts, before, nil)
	checkVaultBooks(t, market, "collected")
	yesD, noD, budget := VaultState(market)
	if routerBalance() != 0 || !yesD.IsZero() || !noD.IsZero() || !budget.IsZero() || positions.Size() != 0 {
		t.Fatal("the router keeps collateral, shares or a record of the market")
	}
	if !pamm.GetMarket(market).CollateralLocked.Eq(shares.TotalSupply(market)) {
		t.Fatal("the winning shares are not backed one to one")
	}
	t.Logf("AMM buy %s YES; vault offer %d bps, invoice %s; claim %s; cooldown left at the close %d s",
		ammQuote.Shares.String(), offer, invoice.String(), shown.String(), left)
}
