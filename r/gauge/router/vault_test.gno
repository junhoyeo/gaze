package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

func TestVaultDepositAfterPartialSale(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Partial vault fill", 0)
	noId := pamm.GetMarket(market).NoId
	testing.SetRealm(testing.NewUserRealm(bob()))
	// Choose a supply that does not divide the scaled sale proceeds.
	fundRouter(100_001)
	_, first := MintAndVault(cross(cur), market, math.I64(100_001), true, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(25_250)
	quote, _ := QuoteBuy(market, false, math.I64(25_250))
	full := QuoteBootstrapBuy(market, false, math.I64(25_250))
	bought, _ := Buy(cross(cur), market, false, math.I64(25_250), zero(), alice())
	eqUint(t, "NO bought", bought, 50_000)
	if !quote.Eq(bought) || !full.VaultShares.Eq(bought) {
		t.Fatal("NO vault quotes disagreed with the fill")
	}

	// A second deposit equal to the remaining inventory buys half the units.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundRouter(50_001)
	_, second := MintAndVault(cross(cur), market, math.I64(50_001), true, carol())
	eqUint(t, "new units", second, 100_001)
	eqUint(t, "first provider proceeds", GetUserFullPosition(market, bob()).Claimable, 25_250)
	eqUint(t, "new provider proceeds", GetUserFullPosition(market, carol()).Claimable, 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, false, first, bob())
	eqUint(t, "first provider NO", shares.BalanceOf(bob(), noId), 50_001)
	before := coinBalanceOf(bob())
	ClaimProceeds(cross(cur), market, bob())
	if coinBalanceOf(bob())-before != 25_250 || !invariantOk(market) {
		t.Fatal("old proceeds or remaining inventory were misallocated")
	}
	testing.SetRealm(testing.NewUserRealm(carol()))
	ageDeposit(market, carol())
	WithdrawFromVault(cross(cur), market, false, second, carol())
	eqUint(t, "new provider NO", shares.BalanceOf(carol(), noId), 50_001)
	eqUint(t, "remaining proceeds", GetUserFullPosition(market, carol()).Claimable, 0)
}

func TestDepletedVaultReopensBeforeOldHolderExits(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Reopened vault", 0)
	noId := pamm.GetMarket(market).NoId
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	_, old := MintAndVault(cross(cur), market, math.I64(100_000), true, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50_500)
	Buy(cross(cur), market, false, math.I64(50_500), zero(), alice())
	eqUint(t, "sold inventory", shares.BalanceOf(alice(), noId), 100_000)

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundRouter(40_000)
	_, fresh := MintAndVault(cross(cur), market, math.I64(40_000), true, carol())
	eqUint(t, "fresh units", fresh, 40_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	out, _ := WithdrawFromVault(cross(cur), market, false, old, bob())
	eqUint(t, "old units closed", out, 0)
	eqUint(t, "old provider NO", shares.BalanceOf(bob(), noId), 0)
	eqUint(t, "old proceeds", ClaimProceeds(cross(cur), market, bob()), 50_500)
	testing.SetRealm(testing.NewUserRealm(carol()))
	ageDeposit(market, carol())
	WithdrawFromVault(cross(cur), market, false, fresh, carol())
	eqUint(t, "fresh deposit returned", shares.BalanceOf(carol(), noId), 40_000)
	eqUint(t, "remaining inventory", shares.BalanceOf(routerAddr(), noId), 0)
}

func TestMintFallbackRetainsSaleProceeds(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Returning mint buyer", 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	Buy(cross(cur), market, true, math.I64(100_000), zero(), bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50_500)
	Buy(cross(cur), market, false, math.I64(50_500), zero(), alice())
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	fundRouter(20_000)
	_, source := Buy(cross(cur), market, true, math.I64(20_000), zero(), bob())
	if source != "mint" || WithdrawCooldownRemaining(market, bob()) <= 0 {
		t.Fatal("expected a fresh mint deposit with the normal cooldown")
	}
	_, units, pending := PositionOf(market, bob())
	eqUint(t, "reopened units", units, 20_000)
	eqUint(t, "earned before mint", pending, 50_500)
	ageDeposit(market, bob())
	before := coinBalanceOf(bob())
	ClaimProceeds(cross(cur), market, bob())
	if coinBalanceOf(bob())-before != 50_500 {
		t.Fatal("mint lost the existing proceeds")
	}
	eqUint(t, "claimed once", GetUserFullPosition(market, bob()).Claimable, 0)
}

func TestRebalancedInventoryRemainsWithItsProviders(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Rebalance ownership", 1_000_000)
	noId := pamm.GetMarket(market).NoId
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	_, bobUnits := MintAndVault(cross(cur), market, math.I64(100_000), true, bob())
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundRouter(20_000)
	_, carolUnits := MintAndVault(cross(cur), market, math.I64(20_000), false, carol())
	sold, received := RebalanceBootstrapVault(cross(cur), market, zero(), 0)
	eqUint(t, "NO swapped", sold, 40_000)
	yes, no := PreviewVaultWithdrawal(market, bob(), false, bobUnits)
	if !yes.Eq(received) || !no.Eq(math.I64(60_000)) {
		t.Fatal("the NO provider must own the swap output")
	}

	// Both baskets now supply YES. The buyer spends exactly one quoted lot.
	testing.SetRealm(testing.NewUserRealm(alice()))
	price := buyPrice(TwapPriceBps(market))
	fundRouter(price)
	out, _ := Buy(cross(cur), market, true, math.I64(price), zero(), alice())
	eqUint(t, "YES sold", out, 10_000)
	yes, no = PreviewVaultWithdrawal(market, bob(), false, bobUnits)
	if yes.IsZero() || !yes.Lt(received) {
		t.Fatal("the sale did not consume rebalanced YES")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, false, bobUnits, bob())
	if !shares.BalanceOf(bob(), market).Eq(math.Add(math.I64(100_000), yes)) ||
		!shares.BalanceOf(bob(), noId).Eq(no) {
		t.Fatal("in-kind redemption did not match the preview")
	}
	bobPaid := ClaimProceeds(cross(cur), market, bob())
	testing.SetRealm(testing.NewUserRealm(carol()))
	ageDeposit(market, carol())
	WithdrawFromVault(cross(cur), market, true, carolUnits, carol())
	carolPaid := ClaimProceeds(cross(cur), market, carol())
	eqUint(t, "total sale payouts", math.Add(bobPaid, carolPaid), price)
	if !math.Add(shares.BalanceOf(carol(), market), yes).Eq(math.Add(received, math.I64(10_000))) {
		t.Fatal("remaining YES was not fully redeemed")
	}
	eqUint(t, "remaining router YES", shares.BalanceOf(routerAddr(), market), 0)
	eqUint(t, "remaining router NO", shares.BalanceOf(routerAddr(), noId), 0)
	if !invariantOk(market) {
		t.Fatal("orphaned inventory after all exits")
	}
}


// The tests below drive a basket down to a few tokens and refill it, again and
// again. Before baskets closed, every refill multiplied the units by about the
// refill over the remainder, until a whole sale added nothing to the proceeds
// index and the last holder to leave collected every holder's proceeds.

func dave() address {
	return address("g1dave00000000000000000000000000000000000")
}

// buyNoLeaving buys NO from the vault so that only about dust NO remains.
func buyNoLeaving(cur realm, market string, dust int64) {
	v := getVault(market)
	want := math.Sub(v.NoShares, math.I64(dust))
	c := collateralForShares(want, buyPrice(midPrice(market, false)))
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(math.ToInt64(c))
	Buy(cross(cur), market, false, c, zero(), alice())
	testing.SetOriginSend(chain.NewCoins())
}

func vaultIn(cur realm, who address, market string, amount int64) *uint256.Uint {
	testing.SetRealm(testing.NewUserRealm(who))
	fundRouter(amount)
	_, units := MintAndVault(cross(cur), market, math.I64(amount), true, who)
	testing.SetOriginSend(chain.NewCoins())
	return units
}

// exitAll withdraws every NO unit of a provider and claims its proceeds. It
// returns the collateral paid and the NO shares received.
func exitAll(cur realm, who address, market string) (int64, int64) {
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	noId := pamm.GetMarket(market).NoId
	_, units, _ := PositionOf(market, who)
	coins, held := coinBalanceOf(who), shares.BalanceOf(who, noId)
	if !units.IsZero() {
		WithdrawFromVault(cross(cur), market, false, units, who)
	}
	if _, _, pending := PositionOf(market, who); !pending.IsZero() {
		ClaimProceeds(cross(cur), market, who)
	}
	return coinBalanceOf(who) - coins, math.ToInt64(math.Sub(shares.BalanceOf(who, noId), held))
}

func dustRounds(cur realm, market string, rounds int, dust int64) {
	vaultIn(cur, dave(), market, 1_000_000)
	for i := 0; i < rounds; i++ {
		buyNoLeaving(cur, market, dust)
		vaultIn(cur, dave(), market, 1_000_000)
	}
}

func exitOrderPayouts(cur realm, t *testing.T, bobFirst bool) (int64, int64, int64, int64) {
	resetRealm()
	market := bootstrap(cur, t, "Exit order "+boolString(bobFirst), 0)
	dustRounds(cur, market, 4, 2)
	buyNoLeaving(cur, market, 2)
	vaultIn(cur, bob(), market, 1_000_000)
	vaultIn(cur, carol(), market, 1_000_000)
	exitAll(cur, dave(), market)
	buyNoLeaving(cur, market, 2)
	var bobPaid, carolPaid, bobNo, carolNo int64
	if bobFirst {
		bobPaid, bobNo = exitAll(cur, bob(), market)
		carolPaid, carolNo = exitAll(cur, carol(), market)
	} else {
		carolPaid, carolNo = exitAll(cur, carol(), market)
		bobPaid, bobNo = exitAll(cur, bob(), market)
	}
	if !invariantOk(market) {
		t.Fatal("vault books disagree after every provider left")
	}
	return bobPaid, carolPaid, bobNo, carolNo
}

func TestPayoutsDoNotDependOnExitOrder(cur realm, t *testing.T) {
	b1, c1, bNo1, cNo1 := exitOrderPayouts(cur, t, true)
	b2, c2, bNo2, cNo2 := exitOrderPayouts(cur, t, false)
	// Two equal providers split the sale, and the last to leave takes at most the
	// one unit that integer division leaves.
	if b1+c1 != b2+c2 || b1+c1 < 1_000_000 {
		t.Fatalf("the sale was not paid out in full: %d and %d", b1+c1, b2+c2)
	}
	for _, d := range []int64{b1 - c1, b2 - c2, b1 - b2, c1 - c2, bNo1 - cNo1, bNo2 - cNo2} {
		if d < -1 || d > 1 {
			t.Fatalf("exit order changed the payouts: bob %d/%d carol %d/%d, NO bob %d/%d carol %d/%d",
				b1, b2, c1, c2, bNo1, bNo2, cNo1, cNo2)
		}
	}
}

func TestDustRefillsDoNotOverflowTheBasket(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Dust refills", 0)
	dustRounds(cur, market, 30, 1)
	b := getVault(market).no
	if b.units.Gt(math.Mul(math.Add(b.yes, b.no), math.I64(maxUnitsPerToken))) {
		t.Fatalf("an open basket kept %s units for %s tokens", b.units.String(), b.no.String())
	}
	// Dave held units in each closed basket and moved to the open one on every
	// refill, so his dust came back to him and nothing is stranded.
	v := getVault(market)
	if !v.closedYes.IsZero() || !v.closedNo.IsZero() {
		t.Fatalf("closed baskets still hold %s YES and %s NO", v.closedYes.String(), v.closedNo.String())
	}
	exitAll(cur, dave(), market)
	eqUint(t, "router NO after every exit", shares.BalanceOf(routerAddr(), pamm.GetMarket(market).NoId), 0)
}

// A provider who stays in a closed basket keeps its remaining tokens and its
// proceeds, and the settlement sweep after resolution does not take them.
func TestClosedBasketTokensStayWithTheirHolder(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	InitTreasury(cross(cur), alice())
	market := bootstrapClosable(cur, t, "Closed basket holder", 0)
	noId := pamm.GetMarket(market).NoId
	// Ten million units on three tokens is above the sold-out rate, so Carol's
	// deposit closes Bob's basket and opens a new one.
	vaultIn(cur, bob(), market, 10_000_000)
	buyNoLeaving(cur, market, 3)
	left := getVault(market).NoShares.Clone()
	vaultIn(cur, carol(), market, 1_000_000)
	v := getVault(market)
	if left.IsZero() || !v.closedNo.Eq(left) {
		t.Fatalf("the closed basket holds %s NO of %s left", v.closedNo.String(), left.String())
	}
	eqUint(t, "open NO", v.no.no, 1_000_000)

	// NO wins. Once Carol leaves, the open baskets are empty and the sweep claims
	// the router's winning shares, but it must leave Bob's three NO in place.
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	pamm.Resolve(cross(cur), market, false)
	exitAll(cur, carol(), market)
	FinalizeMarket(cross(cur), market)
	if !shares.BalanceOf(routerAddr(), noId).Eq(left) {
		t.Fatal("the sweep took the NO of the closed basket")
	}
	paid, no := exitAll(cur, bob(), market)
	if !math.I64(no).Eq(left) || paid <= 0 {
		t.Fatalf("the closed basket paid %d and %d NO", paid, no)
	}
	eqUint(t, "router NO after every exit", shares.BalanceOf(routerAddr(), noId), 0)
}
