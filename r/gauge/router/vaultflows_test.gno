package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

// Integration tests of VAULT-SPEC section 7 that run through the public router
// functions. Items 2 and 3 are TestPayoutsDoNotDependOnExitOrder and
// TestDustRefillsDoNotOverflowTheVault in vault_test.gno, item 6 is in
// vaultreceiver_test.gno and item 9 in vaultfinalize_test.gno.

func erin() address {
	return testutils.TestAddress("erin")
}

// checkVaultBooks fails unless the vault of a market is consistent with what
// the router holds. Per side: P is in range, the compounded deposits sum to at
// most the owned inventory, the scores to at most L and the unrealized rewards
// to at most the part of the pot the side holds (invariantOk); D equals the
// router's balance of that side's token; and no single gain or the sum of all
// gains needs the cap at the sale collateral the side holds. Overall: the
// router's collateral is exactly the budget not allocated to a side, plus the
// sale collateral and the part of the pot each side holds, plus every
// depositor's pending collateral, so providers are owed no more than the
// router has received and not paid out.
func checkVaultBooks(t *testing.T, market string, step string) {
	t.Helper()
	if !invariantOk(market) {
		t.Fatalf("%s: the books of a vault side are inconsistent (invariantOk)", step)
	}
	v := getVault(market)
	m := pamm.GetMarket(market)
	if !shares.BalanceOf(routerAddr(), m.Id).Eq(v.yes.total) ||
		!shares.BalanceOf(routerAddr(), m.NoId).Eq(v.no.total) {
		t.Fatalf("%s: D differs from the router's shares", step)
	}
	owed := zero()
	for _, isYes := range []bool{true, false} {
		s := v.side(isYes)
		gains := zero()
		positions.Iterate(market+"/", market+"0", func(_ string, value any) bool {
			st := value.(*Position).stake(isYes)
			g := uncappedGain(s, st)
			if g.Gt(s.collateral) {
				t.Fatalf("%s: the gain cap binds", step)
			}
			gains = math.Add(gains, g)
			owed = math.Add(owed, st.pending)
			return false
		})
		if gains.Gt(s.collateral) {
			t.Fatalf("%s: gains %s exceed the side's collateral %s", step, gains.String(),
				s.collateral.String())
		}
		owed = math.Add(owed, math.Add(s.collateral, s.budgetRemaining()))
	}
	if !math.Add(owed, v.Budget).Eq(math.I64(routerBalance())) {
		t.Fatalf("%s: router holds %d, books say %s", step, routerBalance(),
			math.Add(owed, v.Budget).String())
	}
}

// rng is a deterministic linear congruential generator. Its low bits have
// short periods, so it draws from the high bits.
type rng struct{ seed int64 }

func (r *rng) next(n int64) int64 {
	r.seed = (r.seed*1103515245 + 12345) % 2147483648
	return (r.seed >> 8) % n
}

func stakeOf(market string, who address, isYes bool) *sideStake {
	p := getPositionIfAny(market, who)
	if p == nil {
		return newSideStake()
	}
	return p.stake(isYes)
}

// randomStep runs one public router operation chosen by r on an open market
// and returns its name. Every operation is sized so that it does not abort.
var randomStep = func(cur realm, market string, r *rng, actors []address) string {
	who := actors[r.next(int64(len(actors)))]
	isYes := r.next(2) == 0
	v := getVault(market)
	testing.SetRealm(testing.NewUserRealm(who))
	defer testing.SetOriginSend(chain.NewCoins())
	switch r.next(8) {
	case 0:
		amount := 1 + r.next(200_000)
		fundRouter(amount)
		MintAndVault(cross(cur), market, amount, !isYes, who)
		return "MintAndVault"
	case 1:
		held := shares.BalanceOf(who, sideOf(market, isYes))
		if held.IsZero() {
			return "skip"
		}
		amount := math.Add(math.I64(1), math.Mod(math.I64(r.next(1<<31)), held))
		DepositToVault(cross(cur), market, isYes, amount, who)
		return "DepositToVault"
	case 2:
		if stakeOf(market, who, isYes).amount.IsZero() {
			return "skip"
		}
		ageDeposit(market, who)
		units := v.side(isYes).compounded(stakeOf(market, who, isYes))
		want := math.Add(math.I64(1), math.MulDiv(units, math.I64(r.next(16)), math.I64(10)))
		WithdrawFromVault(cross(cur), market, isYes, want, who)
		return "WithdrawFromVault"
	case 3:
		// A buy that pays the vault's invoice for part of its offer, so the
		// vault fills it.
		price, offered := vaultOffer(market, isYes)
		if offered.IsZero() {
			return "skip"
		}
		q := math.Add(math.I64(1), math.Mod(math.I64(r.next(1<<31)), offered))
		c := math.ToInt64(invoiceFor(q, price))
		fundRouter(c)
		Buy(cross(cur), market, isYes, c, 0, who)
		return "Buy"
	case 4:
		// A sale of part of the actor's shares through the pool, skipped when
		// the pool has no route for it.
		held := shares.BalanceOf(who, sideOf(market, isYes))
		if held.IsZero() {
			return "skip"
		}
		amount := math.Add(math.I64(1), math.Mod(math.I64(r.next(1<<31)), held))
		if QuoteSell(market, isYes, amount).IsZero() {
			return "skip"
		}
		Sell(cross(cur), market, isYes, amount, zero(), who)
		return "Sell"
	case 5:
		// Time passes: share-time accrues for the budget, and old states of
		// the pool leave its window.
		testing.SkipHeights(1 + r.next(60))
		return "Wait"
	case 6:
		amount := 1 + r.next(50_000)
		fundRouter(amount)
		FundBudget(cross(cur), market, amount)
		return "FundBudget"
	default:
		ageDeposit(market, who)
		if _, _, c := PositionOf(market, who); c.IsZero() {
			return "skip"
		}
		ClaimProceeds(cross(cur), market, who)
		return "ClaimProceeds"
	}
}

// exitEverything withdraws both sides of a provider and claims, checking the
// books after each operation. After the close it also claims for a provider
// that has nothing to collect but share-time whose part of the pot is not
// realized yet, which realizes the part, even when it is zero.
func exitEverything(cur realm, t *testing.T, market string, who address) {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	for _, isYes := range []bool{true, false} {
		if !stakeOf(market, who, isYes).amount.IsZero() {
			WithdrawFromVault(cross(cur), market, isYes, math.I64(1<<62), who)
			checkVaultBooks(t, market, "exit withdrawal")
		}
	}
	unrealized := stakeOf(market, who, true).participates() || stakeOf(market, who, false).participates()
	if _, _, c := PositionOf(market, who); !c.IsZero() || (unrealized && !pamm.TradingOpen(market)) {
		ClaimProceeds(cross(cur), market, who)
		checkVaultBooks(t, market, "exit claim")
	}
}

// The randomized sequence of VAULT-SPEC section 7 item 1, through the public
// router functions: deposits, withdrawals, vault fills, sales through the pool,
// time, budget top-ups and claims, with the books checked after each. The pool
// is deep enough for the vault to offer every side the sequence builds. At the
// close the budget is allocated without moving a share; then every provider
// exits, and finalization leaves the router nothing.
func TestRandomRouterSequenceKeepsVaultBooks(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Random vault sequence", deepSeed)
	warmUp()
	useTestTreasury()
	actors := []address{alice(), bob(), carol(), dave(), erin()}
	r := &rng{seed: 20261212}
	counts := map[string]int{}
	checkFreeReserve(t, "bootstrap")
	for i := 0; i < 160; i++ {
		op := randomStep(cur, market, r, actors)
		counts[op]++
		checkVaultBooks(t, market, op)
		checkFreeReserve(t, op)
	}
	for _, op := range []string{"MintAndVault", "DepositToVault", "WithdrawFromVault", "Buy", "Sell",
		"Wait", "FundBudget", "ClaimProceeds"} {
		if counts[op] == 0 {
			t.Fatalf("the sequence never ran %s", op)
		}
	}

	// Close the market and settle: the budget is allocated, and no share moves.
	m := pamm.GetMarket(market)
	routerYes, routerNo := shares.BalanceOf(routerAddr(), m.Id), shares.BalanceOf(routerAddr(), m.NoId)
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	_, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "pairs merged at settlement", merged, 0)
	if !shares.BalanceOf(routerAddr(), m.Id).Eq(routerYes) || !shares.BalanceOf(routerAddr(), m.NoId).Eq(routerNo) {
		t.Fatal("settlement moved vault shares")
	}
	checkVaultBooks(t, market, "SettleRebalanceBudget")
	checkFreeReserve(t, "SettleRebalanceBudget")
	for _, who := range actors {
		exitEverything(cur, t, market, who)
		checkFreeReserve(t, "exit")
	}
	if vaultHasDeposits(market) {
		t.Fatal("a deposit remains after every provider left")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.Resolve(cross(cur), market, r.next(2) == 0)
	FinalizeMarket(cross(cur), market)
	checkFreeReserve(t, "FinalizeMarket")
	if routerBalance() != 0 {
		t.Fatalf("router kept %d after the last exit and finalize", routerBalance())
	}
}

func TestTurnoverKeepsTheWholeSideForSale(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Turnover", deepSeed)
	providers := []address{bob(), carol(), dave()}
	vaultIn(cur, dave(), market, 1_000_000)
	for i := 0; i < 40; i++ {
		_, d, _ := VaultState(market)
		quote := QuoteBootstrapBuy(market, false, math.Mul(d, math.I64(2)))
		if !quote.VaultShares.Eq(math.Sub(d, math.I64(1))) {
			t.Fatalf("round %d: the vault offers %s of %s", i, quote.VaultShares.String(), d.String())
		}
		half := math.ToInt64(d) / 2
		buyNoLeaving(cur, market, half)
		_, left, _ := VaultState(market)
		vaultIn(cur, providers[i%3], market, math.ToInt64(math.Sub(d, left)))
		checkVaultBooks(t, market, "turnover round")
	}
	// The last round's inventory sells in full, all but the floor share.
	_, d, _ := VaultState(market)
	buyFromVault(cur, market, false, math.Sub(d, math.I64(1)))
	_, d, _ = VaultState(market)
	eqUint(t, "floor after selling everything", d, 1)
	checkVaultBooks(t, market, "final sale")
}

// buyFromVault has Alice pay the vault's invoice for q shares of one side, at
// the offer price rounded up, and returns that invoice. A vault that offers
// exactly q shares sells all of them for it. One that offers more sells q, or
// q + 1 when the rounded invoice of q shares also pays for one more.
var buyFromVault = func(cur realm, market string, isYes bool, q *uint256.Uint) int64 {
	pay := math.ToInt64(invoiceFor(q, fillPrice(market, isYes)))
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(pay)
	Buy(cross(cur), market, isYes, pay, 0, alice())
	testing.SetOriginSend(chain.NewCoins())
	return pay
}

// largeSide is the largest vault side a test market can sell in full: the pool
// must hold at least as many shares of each token to cover the offer, and the
// collateral behind the pool seed and the side together stays below 2^63.
const largeSide int64 = 3 << 60

func TestLargePoolSellsAllButOneShare(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Large pool", largeSide)
	noId := pamm.GetMarket(market).NoId
	vaultIn(cur, bob(), market, largeSide-1_000_000)
	vaultIn(cur, carol(), market, 1_000_000)
	_, d, _ := VaultState(market)
	eqUint(t, "D", d, largeSide)

	before := shares.BalanceOf(alice(), noId)
	cost := buyFromVault(cur, market, false, math.Sub(d, math.I64(1)))
	_, left, _ := VaultState(market)
	eqUint(t, "D after the sale", left, 1)
	if math.Sub(shares.BalanceOf(alice(), noId), before).Lt(math.Sub(d, math.I64(1))) {
		t.Fatal("the buyer did not receive D - 1 shares")
	}
	checkVaultBooks(t, market, "large sale")

	bobPaid, bobShares := exitAll(cur, bob(), market)
	checkVaultBooks(t, market, "first exit")
	carolPaid, carolShares := exitAll(cur, carol(), market)
	checkVaultBooks(t, market, "remaining provider exit")
	if bobShares+carolShares > 1 {
		t.Fatalf("providers took %d shares of the floor share", bobShares+carolShares)
	}
	if paid := bobPaid + carolPaid; paid > cost || paid < cost-2 {
		t.Fatalf("providers were paid %d for a sale of %d", paid, cost)
	}
	if getVault(market).no.deposits != 0 {
		t.Fatal("a NO deposit remains")
	}
}

// resolutionExits runs the exits after resolution of VAULT-SPEC D4 on a fresh
// market: providers deposit on both sides, a buyer takes part of each side,
// a budget is funded, and the market is resolved for outcome. With
// finalizeFirst, FinalizeMarket runs right after the resolution, while every
// deposit remains, which also freezes the budget, and again after each exit;
// otherwise the settlement freezes the budget and FinalizeMarket runs once,
// after the last exit. Each provider must receive exactly the shares and the
// collateral the views reported just before its exit. It returns what each
// provider received over the run and what the treasury received.
var resolutionExits = func(cur realm, t *testing.T, outcome, finalizeFirst bool) ([]payout, int64) {
	resetRealm()
	market := pricedClosable(cur, t, "Resolution exits "+boolString(outcome)+" "+boolString(finalizeFirst))
	m := pamm.GetMarket(market)
	useTestTreasury()
	providers := []address{bob(), carol(), dave()}
	depositSide(cur, bob(), market, true, 100_000)
	depositSide(cur, carol(), market, false, 70_001)
	depositSide(cur, dave(), market, true, 33_333)
	depositSide(cur, dave(), market, false, 12_345)
	start := []payout{}
	for _, who := range providers {
		start = append(start, payoutOf(market, who))
	}
	testing.SetRealm(testing.NewUserRealm(erin()))
	fundRouter(20_000)
	Buy(cross(cur), market, true, 20_000, 0, erin())
	fundRouter(9_999)
	Buy(cross(cur), market, false, 9_999, 0, erin())
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(30_000)
	FundBudget(cross(cur), market, 30_000)
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(100)

	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	pamm.Resolve(cross(cur), market, outcome)
	checkVaultBooks(t, market, "resolution")
	treasuryBefore := coinBalanceOf(treasuryAddr())
	// The views include a provider's reward once the budget is frozen. In the
	// first run FinalizeMarket freezes it, in the second the settlement.
	if finalizeFirst {
		FinalizeMarket(cross(cur), market)
		if !IsFinalized(market) {
			t.Fatal("the market is not finalized while its deposits remain")
		}
		checkVaultBooks(t, market, "finalization before the exits")
	} else {
		SettleRebalanceBudget(cross(cur), market)
	}
	for _, who := range providers {
		yesUnits, noUnits, claimable := PositionOf(market, who)
		before := payoutOf(market, who)
		exitEverything(cur, t, market, who)
		got := payoutOf(market, who).minus(before)
		if got.yes != math.ToInt64(yesUnits) || got.no != math.ToInt64(noUnits) || got.coins != math.ToInt64(claimable) {
			t.Fatalf("provider %s received %d YES, %d NO and %d; its position was %s YES, %s NO and %s",
				who.String(), got.yes, got.no, got.coins, yesUnits.String(), noUnits.String(), claimable.String())
		}
		if finalizeFirst {
			testing.SetRealm(testing.NewUserRealm(alice()))
			FinalizeMarket(cross(cur), market)
			checkVaultBooks(t, market, "finalization after an exit")
		}
	}
	if vaultHasDeposits(market) {
		t.Fatal("a deposit remains after every provider left")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	FinalizeMarket(cross(cur), market)
	if routerBalance() != 0 || !IsFinalized(market) {
		t.Fatalf("finalize left the router %d", routerBalance())
	}
	// The ownerless winning shares are redeemed; the losing side's shares
	// cannot be, and stay with the router as the side's ownerless inventory.
	v := getVault(market)
	win, lose := v.side(outcome), v.side(!outcome)
	winId, loseId := m.NoId, m.Id
	if outcome {
		winId, loseId = m.Id, m.NoId
	}
	if !win.total.IsZero() || !shares.BalanceOf(routerAddr(), winId).IsZero() {
		t.Fatal("the router still holds winning vault shares after finalize")
	}
	if !shares.BalanceOf(routerAddr(), loseId).Eq(lose.total) || !lose.unowned.Eq(math.Mul(lose.total, sideFine())) {
		t.Fatal("the losing side's books differ from the router's shares")
	}
	out := []payout{}
	for i, who := range providers {
		out = append(out, payoutOf(market, who).minus(start[i]))
	}
	return out, coinBalanceOf(treasuryAddr()) - treasuryBefore
}

// Finalization does not wait for the providers (VAULT-SPEC D4, section 7): for
// each outcome, a market finalized while every deposit remains, and swept again
// after each exit, pays every provider and the treasury exactly what the same
// market pays when it is finalized after the last exit.
func TestFinalizationLeavesEveryProviderItsPosition(cur realm, t *testing.T) {
	defer keepTreasury()()
	for _, outcome := range []bool{true, false} {
		first, firstTreasury := resolutionExits(cur, t, outcome, true)
		last, lastTreasury := resolutionExits(cur, t, outcome, false)
		t.Logf("outcome %v: the treasury received %d and %d", outcome, firstTreasury, lastTreasury)
		sameLifetimePayouts(t, []address{bob(), carol(), dave()}, last, first, lastTreasury, firstTreasury)
	}
}

// Settlement allocates the budget and moves no share: neither side's inventory
// is merged or sold at the close (VAULT-SPEC D2). On a market whose pool price
// sits above even odds, Bob supplies YES and Carol NO for a while, the market
// closes, and the settlement leaves the router's shares, the share supplies
// and the router's collateral as they were. Each provider then withdraws the
// deposit it made, unsold, and the two claim the budget between them.
func TestSettlementMovesNoVaultShares(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Settlement moves no shares", 1_000_000)
	m := pamm.GetMarket(market)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(80_000)
	if _, source := Buy(cross(cur), market, true, 80_000, 0, alice()); source != "amm" {
		t.Fatalf("source: %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	warmUp()
	if p := TwapPriceBps(market); p < 5300 {
		t.Fatalf("TWAP not skewed: %d", p)
	}
	depositSide(cur, bob(), market, true, 50_000)
	depositSide(cur, carol(), market, false, 80_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(40_000)
	FundBudget(cross(cur), market, 40_000)
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(100)

	routerYes, routerNo := shares.BalanceOf(routerAddr(), m.Id), shares.BalanceOf(routerAddr(), m.NoId)
	supplyYes, supplyNo := shares.TotalSupply(m.Id), shares.TotalSupply(m.NoId)
	coins := routerBalance()
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	allocated, merged := SettleRebalanceBudget(cross(cur), market)
	eqUint(t, "pairs merged", merged, 0)
	eqUint(t, "budget allocated", allocated, 40_000)
	for _, c := range []struct {
		label         string
		before, after *uint256.Uint
	}{
		{"router YES", routerYes, shares.BalanceOf(routerAddr(), m.Id)},
		{"router NO", routerNo, shares.BalanceOf(routerAddr(), m.NoId)},
		{"YES supply", supplyYes, shares.TotalSupply(m.Id)},
		{"NO supply", supplyNo, shares.TotalSupply(m.NoId)},
	} {
		if !c.after.Eq(c.before) {
			t.Fatalf("%s moved from %s to %s", c.label, c.before.String(), c.after.String())
		}
	}
	if routerBalance() != coins {
		t.Fatalf("settlement moved the router's collateral from %d to %d", coins, routerBalance())
	}
	checkVaultBooks(t, market, "settlement")

	bobPaid, bobYes := exitAllSide(cur, market, bob(), true)
	carolPaid, carolNo := exitAllSide(cur, market, carol(), false)
	if bobYes != 50_000 || carolNo != 80_000 {
		t.Fatalf("the providers withdrew %d YES and %d NO", bobYes, carolNo)
	}
	if paid := bobPaid + carolPaid; paid > 40_000 || paid < 40_000-2 {
		t.Fatalf("the providers claimed %d of a budget of 40000", paid)
	}
	checkVaultBooks(t, market, "exits")
}

// exitAllSide withdraws a provider's deposit on one side and claims. It
// returns the collateral and the shares received.
func exitAllSide(cur realm, market string, who address, isYes bool) (int64, int64) {
	id := sideOf(market, isYes)
	coins, held := coinBalanceOf(who), shares.BalanceOf(who, id)
	exitSide(cur, market, who, isYes)
	testing.SetRealm(testing.NewUserRealm(who))
	ClaimProceeds(cross(cur), market, who)
	return coinBalanceOf(who) - coins, math.ToInt64(math.Sub(shares.BalanceOf(who, id), held))
}

// The one-share floor: a side with a deposit offers all but one share, a side
// without offers none, and a buyer cannot take the last share.
func TestVaultSideKeepsOneShareFromSale(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "One-share floor", 1_000_000)
	warmUp()
	depositSide(cur, bob(), market, true, 10_000)
	v := getVault(market)
	eqUint(t, "YES for sale", v.yes.forSale(), 9_999)
	eqUint(t, "NO for sale", v.no.forSale(), 0)

	pay(cur, alice(), 50_000)
	Buy(cross(cur), market, true, 50_000, 0, alice())
	testing.SetOriginSend(chain.NewCoins())
	eqUint(t, "YES left in the vault", v.yes.total, 1)
	eqUint(t, "YES for sale after the buy", v.yes.forSale(), 0)
	checkVaultBooks(t, market, "after the buy")
}
