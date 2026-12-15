package router

import (
	"chain"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func TestVaultDepositAfterPartialSale(cur realm, t *testing.T) {
	resetRealm()
	market := pricedMarket(cur, t, "Partial vault fill")
	noId := pamm.GetMarket(market).NoId
	testing.SetRealm(testing.NewUserRealm(bob()))
	// Choose a supply that does not divide the scaled sale proceeds.
	fundRouter(100_001)
	_, first := MintAndVault(cross(cur), market, 100_001, true, bob())
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(25_250)
	quote, _ := QuoteBuy(market, false, math.I64(25_250))
	full := QuoteBootstrapBuy(market, false, math.I64(25_250))
	bought, _ := Buy(cross(cur), market, false, 25_250, 0, alice())
	eqUint(t, "NO bought", bought, 50_000)
	if !quote.Eq(bought) || !full.VaultShares.Eq(bought) {
		t.Fatal("NO vault quotes disagreed with the fill")
	}

	// A second deposit adds its shares one to one. Bob's proceeds and deposit
	// lose at most one unit each to the floor.
	testing.SetRealm(testing.NewUserRealm(carol()))
	fundRouter(50_001)
	_, second := MintAndVault(cross(cur), market, 50_001, true, carol())
	eqUint(t, "new units", second, 50_001)
	eqUint(t, "first provider units", GetUserFullPosition(market, bob()).NoVaultUnits, 50_000)
	eqUint(t, "first provider proceeds", GetUserFullPosition(market, bob()).Claimable, 25_249)
	eqUint(t, "new provider proceeds", GetUserFullPosition(market, carol()).Claimable, 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	WithdrawFromVault(cross(cur), market, false, math.ToInt64(first), bob())
	eqUint(t, "first provider NO", shares.BalanceOf(bob(), noId), 50_000)
	before := coinBalanceOf(bob())
	ClaimProceeds(cross(cur), market, bob())
	if coinBalanceOf(bob())-before != 25_249 || !invariantOk(market) {
		t.Fatal("old proceeds or remaining inventory were misallocated")
	}
	testing.SetRealm(testing.NewUserRealm(carol()))
	ageDeposit(market, carol())
	WithdrawFromVault(cross(cur), market, false, math.ToInt64(second), carol())
	eqUint(t, "new provider NO", shares.BalanceOf(carol(), noId), 50_001)
	eqUint(t, "remaining proceeds", GetUserFullPosition(market, carol()).Claimable, 0)
}

func TestDepletedVaultReopensBeforeOldHolderExits(cur realm, t *testing.T) {
	resetRealm()
	market := pricedMarket(cur, t, "Reopened vault")
	noId := pamm.GetMarket(market).NoId
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	_, old := MintAndVault(cross(cur), market, 100_000, true, bob())
	// 50,500 buys all but the floor share at 5050 for exactly 50,500: the
	// invoice of 99,999 shares, 50,499.495, rounds up.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50_500)
	Buy(cross(cur), market, false, 50_500, 0, alice())
	eqUint(t, "sold inventory", shares.BalanceOf(alice(), noId), 99_999)

	testing.SetRealm(testing.NewUserRealm(carol()))
	fundRouter(40_000)
	_, fresh := MintAndVault(cross(cur), market, 40_000, true, carol())
	eqUint(t, "fresh units", fresh, 40_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	out, _ := WithdrawFromVault(cross(cur), market, false, math.ToInt64(old), bob())
	// The sale took all but the floor share, which stays Bob's.
	eqUint(t, "old provider's last share", out, 1)
	eqUint(t, "old provider NO", shares.BalanceOf(bob(), noId), 1)
	eqUint(t, "old proceeds", ClaimProceeds(cross(cur), market, bob()), 50_500)
	testing.SetRealm(testing.NewUserRealm(carol()))
	ageDeposit(market, carol())
	WithdrawFromVault(cross(cur), market, false, math.ToInt64(fresh), carol())
	eqUint(t, "fresh deposit returned", shares.BalanceOf(carol(), noId), 40_000)
	eqUint(t, "remaining inventory", shares.BalanceOf(routerAddr(), noId), 0)
}

// A buy that the vault and the pool cannot serve mints, and the opposite side
// becomes the buyer's deposit. When the buyer already holds a deposit on that
// side with sale proceeds, the mint adds to the deposit and the proceeds stay
// claimable, once. The pool of pricedMarket refuses a buy of 100,000 under its
// price impact ceiling, so both of Bob's buys reach the mint path.
func TestMintFallbackRetainsSaleProceeds(cur realm, t *testing.T) {
	resetRealm()
	market := pricedMarket(cur, t, "Returning mint buyer")
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	if _, source := Buy(cross(cur), market, true, 100_000, 0, bob()); source != "mint" {
		t.Fatalf("first buy: %s", source)
	}
	// The vault sells all but the floor share of Bob's NO for 50,500.
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(50_500)
	if _, source := Buy(cross(cur), market, false, 50_500, 0, alice()); source != "otc" {
		t.Fatalf("vault buy: %s", source)
	}
	testing.SetOriginSend(chain.NewCoins())
	// A YES deposit of one share balances the vault, so the mint gate lets a
	// YES buy mint again.
	depositSide(cur, carol(), market, true, 1)
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	fundRouter(100_000)
	_, source := Buy(cross(cur), market, true, 100_000, 0, bob())
	if source != "mint" || WithdrawCooldownRemaining(market, bob()) != WithdrawCooldown {
		t.Fatal("expected a fresh mint deposit with the normal cooldown")
	}
	// The floor share stays in Bob's deposit, and the mint adds to it.
	_, units, pending := PositionOf(market, bob())
	eqUint(t, "reopened units", units, 100_001)
	eqUint(t, "earned before mint", pending, 50_500)
	ageDeposit(market, bob())
	before := coinBalanceOf(bob())
	ClaimProceeds(cross(cur), market, bob())
	if coinBalanceOf(bob())-before != 50_500 {
		t.Fatal("mint lost the existing proceeds")
	}
	eqUint(t, "claimed once", GetUserFullPosition(market, bob()).Claimable, 0)
}

// The tests below drive a vault side down to a few shares and refill it, again
// and again. Pro-rata units once grew by about the refill over the remainder on
// every refill, until a whole sale added nothing to the proceeds index. The
// product-sum side rescales P instead.

func dave() address {
	return testutils.TestAddress("dave")
}

// buyNoLeaving buys NO from the vault so that only about dust NO remains.
var buyNoLeaving = func(cur realm, market string, dust int64) {
	v := getVault(market)
	want := math.Sub(v.no.total, math.I64(dust))
	c := collateralForShares(want, fillPrice(market, false))
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(math.ToInt64(c))
	Buy(cross(cur), market, false, math.ToInt64(c), 0, alice())
	testing.SetOriginSend(chain.NewCoins())
}

var vaultIn = func(cur realm, who address, market string, amount int64) *uint256.Uint {
	testing.SetRealm(testing.NewUserRealm(who))
	fundRouter(amount)
	_, units := MintAndVault(cross(cur), market, amount, true, who)
	testing.SetOriginSend(chain.NewCoins())
	return units
}

// exitAll withdraws the whole NO deposit of a provider and claims its proceeds. It
// returns the collateral paid and the NO shares received.
func exitAll(cur realm, who address, market string) (int64, int64) {
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	noId := pamm.GetMarket(market).NoId
	_, units, _ := PositionOf(market, who)
	coins, held := coinBalanceOf(who), shares.BalanceOf(who, noId)
	// A deposit that holds only a fraction of a share is removed by a withdrawal
	// of one share that pays nothing.
	if !stakeOf(market, who, false).amount.IsZero() {
		WithdrawFromVault(cross(cur), market, false, math.MaxInt64(math.ToInt64(units), 1), who)
	}
	if _, _, pending := PositionOf(market, who); !pending.IsZero() {
		ClaimProceeds(cross(cur), market, who)
	}
	return coinBalanceOf(who) - coins, math.ToInt64(math.Sub(shares.BalanceOf(who, noId), held))
}

var dustRounds = func(cur realm, market string, rounds int, dust int64) {
	vaultIn(cur, dave(), market, 1_000_000)
	for i := 0; i < rounds; i++ {
		buyNoLeaving(cur, market, dust)
		vaultIn(cur, dave(), market, 1_000_000)
	}
}

var exitOrderPayouts = func(cur realm, t *testing.T, bobFirst bool) (int64, int64, int64, int64) {
	resetRealm()
	market := pooledMarket(cur, t, "Exit order "+boolString(bobFirst), deepSeed)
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

func TestDustRefillsDoNotOverflowTheVault(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Dust refills", deepSeed)
	dustRounds(cur, market, 30, 1)
	if !invariantOk(market) {
		t.Fatal("vault books broke during the refills")
	}
	exitAll(cur, dave(), market)
	// What stays is rounding dust that nobody owns, at most one share per sale.
	_, dust, _ := VaultState(market)
	if !shares.BalanceOf(routerAddr(), pamm.GetMarket(market).NoId).Eq(dust) || dust.Gt(math.I64(30)) {
		t.Fatalf("router NO after every exit: %s", dust.String())
	}
}

// A deposit can compound to zero shares, for example one share in a side that
// sells all but a few. Its owner must still be able to remove it, or the side
// keeps a deposit forever and never resets.
func TestWithdrawRemovesADepositThatCompoundedToZero(cur realm, t *testing.T) {
	resetRealm()
	market := pooledMarket(cur, t, "Zero compounded deposit", deepSeed)
	vaultIn(cur, bob(), market, 1)
	vaultIn(cur, carol(), market, 1_000_000)
	buyNoLeaving(cur, market, 3)
	_, units, _ := PositionOf(market, bob())
	eqUint(t, "Bob's compounded deposit", units, 0)

	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(market, bob())
	out, _ := WithdrawFromVault(cross(cur), market, false, 1, bob())
	eqUint(t, "shares paid", out, 0)
	if getVault(market).no.deposits != 1 || !invariantOk(market) {
		t.Fatal("the zero deposit was not removed")
	}
	mustAbort(t, "withdraw with no deposit", func() {
		WithdrawFromVault(cross(cur), market, false, 1, bob())
	})
	exitAll(cur, carol(), market)
	if getVault(market).no.deposits != 0 {
		t.Fatal("a NO deposit remains after every provider left")
	}
}
