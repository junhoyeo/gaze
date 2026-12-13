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
// the router holds. Per side: P is in range and the compounded deposits sum to
// at most D (invariantOk); D equals the router's balance of that side's token;
// and no single gain or the sum of all gains needs the cap at the collateral
// the side holds. Overall: the router's collateral is exactly the budget plus
// the collateral the sides hold plus every depositor's pending collateral, so
// depositors are owed no more than the router has received and not paid out.
func checkVaultBooks(t *testing.T, market string, step string) {
	t.Helper()
	if !invariantOk(market) {
		t.Fatalf("%s: P out of range or deposits exceed D", step)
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
		owed = math.Add(owed, s.collateral)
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
		// A buy sized to the vault inventory, so the vault fills most of it.
		avail := v.side(isYes).forSale()
		if avail.IsZero() {
			return "skip"
		}
		q := math.Add(math.I64(1), math.Mod(math.I64(r.next(1<<31)), avail))
		c := math.ToInt64(collateralForShares(q, buyPrice(midPrice(market, isYes))))
		if c == 0 {
			return "skip"
		}
		fundRouter(c)
		Buy(cross(cur), market, isYes, c, 0, who)
		return "Buy"
	case 4:
		// With no pool liquidity a sale merges against the opposite vault side,
		// paid from the budget.
		held := shares.BalanceOf(who, sideOf(market, isYes))
		amount := math.Min(held, v.side(!isYes).forSale())
		amount = math.Min(amount, math.I64(1+r.next(100_000)))
		price := buyPrice(midPrice(market, !isYes))
		for !amount.IsZero() && collateralForShares(amount, price).Gt(v.Budget) {
			amount = math.Div(amount, math.I64(2))
		}
		if amount.IsZero() {
			return "skip"
		}
		Sell(cross(cur), market, isYes, amount, zero(), who)
		return "Sell"
	case 5:
		RebalanceBootstrapVault(cross(cur), market, zero(), 0)
		return "RebalanceBootstrapVault"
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
// books after each operation.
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
	if _, _, c := PositionOf(market, who); !c.IsZero() {
		ClaimProceeds(cross(cur), market, who)
		checkVaultBooks(t, market, "exit claim")
	}
}

func TestRandomRouterSequenceKeepsVaultBooks(cur realm, t *testing.T) {
	resetRealm()
	// No pool liquidity, so sales merge against the vault and buys that the
	// vault cannot fill mint.
	market := bootstrapClosable(cur, t, "Random vault sequence", 0)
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
		"RebalanceBootstrapVault", "FundBudget", "ClaimProceeds"} {
		if counts[op] == 0 {
			t.Fatalf("the sequence never ran %s", op)
		}
	}

	// Close the market and settle: merge pairs, then distribute the budget.
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	SettleRebalanceBudget(cross(cur), market)
	checkVaultBooks(t, market, "SettleRebalanceBudget")
	checkFreeReserve(t, "SettleRebalanceBudget")
	for _, who := range actors {
		exitEverything(cur, t, market, who)
		checkFreeReserve(t, "exit")
	}
	if getVault(market).hasDeposits() {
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
	market := bootstrap(cur, t, "Turnover", 0)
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

// buyFromVault has Alice pay enough for q shares of one side, so a vault with
// q shares for sale sells all of them. It returns the collateral the vault
// takes for them.
var buyFromVault = func(cur realm, market string, isYes bool, q *uint256.Uint) int64 {
	price := buyPrice(midPrice(market, isYes))
	pay := math.MulDivUp(q, math.I64(price), math.I64(math.BPS))
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(math.ToInt64(pay))
	Buy(cross(cur), market, isYes, math.ToInt64(pay), 0, alice())
	testing.SetOriginSend(chain.NewCoins())
	return math.ToInt64(collateralForShares(q, price))
}

func TestLargePoolSellsAllButOneShare(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Large pool", 0)
	noId := pamm.GetMarket(market).NoId
	vaultIn(cur, bob(), market, int64(1)<<62-1_000_000)
	vaultIn(cur, carol(), market, 1_000_000)
	_, d, _ := VaultState(market)
	eqUint(t, "D", d, int64(1)<<62)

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

func TestEveryProviderExitsAfterResolution(cur realm, t *testing.T) {
	for _, outcome := range []bool{true, false} {
		resetRealm()
		market := bootstrapClosable(cur, t, "Resolution exits "+boolString(outcome), 0)
		m := pamm.GetMarket(market)
		useTestTreasury()
		depositSide(cur, bob(), market, true, 100_000)
		depositSide(cur, carol(), market, false, 70_001)
		depositSide(cur, dave(), market, true, 33_333)
		depositSide(cur, dave(), market, false, 12_345)
		testing.SetRealm(testing.NewUserRealm(erin()))
		fundRouter(20_000)
		Buy(cross(cur), market, true, 20_000, 0, erin())
		fundRouter(9_999)
		Buy(cross(cur), market, false, 9_999, 0, erin())
		testing.SetOriginSend(chain.NewCoins())

		testing.SetRealm(testing.NewUserRealm(alice()))
		pamm.CloseMarket(cross(cur), market)
		pamm.Resolve(cross(cur), market, outcome)
		checkVaultBooks(t, market, "resolution")

		for _, who := range []address{bob(), carol(), dave(), erin()} {
			yesD, noD, _ := VaultState(market)
			treasuryBefore := coinBalanceOf(treasuryAddr())
			testing.SetRealm(testing.NewUserRealm(alice()))
			if !FinalizeMarket(cross(cur), market).IsZero() || coinBalanceOf(treasuryAddr()) != treasuryBefore {
				t.Fatal("finalize swept while a deposit remained")
			}
			if y, n, _ := VaultState(market); !y.Eq(yesD) || !n.Eq(noD) {
				t.Fatal("finalize changed the vault while a deposit remained")
			}
			yesUnits, noUnits, claimable := PositionOf(market, who)
			yesHeld, noHeld := shares.BalanceOf(who, m.Id), shares.BalanceOf(who, m.NoId)
			coins := coinBalanceOf(who)
			exitEverything(cur, t, market, who)
			if !math.Sub(shares.BalanceOf(who, m.Id), yesHeld).Eq(yesUnits) ||
				!math.Sub(shares.BalanceOf(who, m.NoId), noHeld).Eq(noUnits) ||
				coinBalanceOf(who)-coins != math.ToInt64(claimable) {
				t.Fatalf("provider %s did not receive its position", who.String())
			}
		}
		if getVault(market).hasDeposits() {
			t.Fatal("a deposit remains after every provider left")
		}
		testing.SetRealm(testing.NewUserRealm(alice()))
		treasuryBefore := coinBalanceOf(treasuryAddr())
		total := FinalizeMarket(cross(cur), market)
		if coinBalanceOf(treasuryAddr())-treasuryBefore != math.ToInt64(total) || routerBalance() != 0 {
			t.Fatal("finalize did not send the remainder to the treasury")
		}
		winId := m.NoId
		if outcome {
			winId = m.Id
		}
		y, n, _ := VaultState(market)
		if !shares.BalanceOf(routerAddr(), winId).IsZero() || !y.IsZero() || !n.IsZero() {
			t.Fatal("the router still holds vault shares after finalize")
		}
	}
}

func TestRebalanceSplitsByTwapAndConservesValue(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Skewed rebalance", 1_000_000)
	m := pamm.GetMarket(market)
	// Move the pool price towards YES before the vault holds anything.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(80_000)
	if _, source := Buy(cross(cur), market, true, 80_000, 0, alice()); source != "amm" {
		t.Fatalf("source: %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	// Two observations of the idle pool make the TWAP its skewed spot price.
	testing.SkipHeights(100)
	UpdateTwap(cross(cur), market)
	testing.SkipHeights(400)
	UpdateTwap(cross(cur), market)
	p := ClampPrice(TwapPriceBps(market))
	if p < 5300 {
		t.Fatalf("TWAP not skewed: %d", p)
	}
	depositSide(cur, bob(), market, true, 50_000)
	depositSide(cur, carol(), market, false, 80_000)

	routerYes, routerNo := shares.BalanceOf(routerAddr(), m.Id), shares.BalanceOf(routerAddr(), m.NoId)
	supplyYes, supplyNo := shares.TotalSupply(m.Id), shares.TotalSupply(m.NoId)
	coins := routerBalance()
	merged, yesValue := RebalanceBootstrapVault(cross(cur), market, zero(), 0)
	eqUint(t, "pairs merged", merged, 49_999)
	eqUint(t, "YES side collateral", yesValue, 49_999*p/math.BPS)
	for _, c := range []struct {
		label         string
		before, after *uint256.Uint
	}{
		{"router YES", routerYes, shares.BalanceOf(routerAddr(), m.Id)},
		{"router NO", routerNo, shares.BalanceOf(routerAddr(), m.NoId)},
		{"YES supply", supplyYes, shares.TotalSupply(m.Id)},
		{"NO supply", supplyNo, shares.TotalSupply(m.NoId)},
	} {
		if !math.Sub(c.before, c.after).Eq(merged) {
			t.Fatalf("%s fell by %s, not by the pairs merged", c.label, math.Sub(c.before, c.after).String())
		}
	}
	if routerBalance()-coins != 49_999 {
		t.Fatalf("router received %d for 49999 pairs", routerBalance()-coins)
	}
	checkVaultBooks(t, market, "rebalance")

	bobPaid, _ := exitAllSide(cur, market, bob(), true)
	carolPaid, _ := exitAllSide(cur, market, carol(), false)
	near(t, "YES provider's collateral", bobPaid, math.ToInt64(yesValue), 1)
	near(t, "NO provider's collateral", carolPaid, 49_999-math.ToInt64(yesValue), 1)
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
