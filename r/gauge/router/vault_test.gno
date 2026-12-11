package router

import (
	"testing"

	"gno.land/p/gauge/math"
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
