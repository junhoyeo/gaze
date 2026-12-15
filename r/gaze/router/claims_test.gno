package router

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// A claim at the market realm redeems the caller's winning shares alone: the
// payout and the resolver fee come from Carol's balance, and the router keeps
// the vault's winning inventory for its provider, who withdraws and claims it
// afterwards.
func TestClaimPreservesVaultInventory(cur realm, t *testing.T) {
	resetRealm()
	for _, yesWins := range []bool{true, false} {
		market := bootstrapClosable(cur, t, "Separate claims "+boolString(yesWins), 0)
		winId := market
		if !yesWins {
			winId = pamm.GetMarket(market).NoId
		}

		// Bob provides the winning side. Carol holds a separate pair.
		testing.SetRealm(testing.NewUserRealm(bob()))
		fundRouter(30_000)
		_, units := MintAndVault(cross(cur), market, 30_000, !yesWins, bob())
		splitFor(cur, carol(), market, 10_000)

		testing.SetRealm(testing.NewUserRealm(alice()))
		pamm.SetResolverFeeBps(cross(cur), 250)
		pamm.CloseMarket(cross(cur), market)
		pamm.Resolve(cross(cur), market, yesWins)
		testing.SetRealm(testing.NewUserRealm(carol()))
		before := coinBalanceOf(carol())
		beforeFee := coinBalanceOf(alice())
		pamm.Claim(cross(cur), market, carol())
		if coinBalanceOf(carol())-before != 9_750 || coinBalanceOf(alice())-beforeFee != 250 {
			t.Fatal("the claim and resolver fee must use Carol's balance alone")
		}
		eqUint(t, "trader balance", shares.BalanceOf(carol(), winId), 0)
		eqUint(t, "vault inventory", shares.BalanceOf(routerAddr(), winId), 30_000)
		eqUint(t, "remaining backing", pamm.GetMarket(market).CollateralLocked, 30_000)

		testing.SetRealm(testing.NewUserRealm(bob()))
		ageDeposit(market, bob())
		WithdrawFromVault(cross(cur), market, yesWins, math.ToInt64(units), bob())
		claimed, payout := pamm.Claim(cross(cur), market, bob())
		eqUint(t, "provider shares", claimed, 30_000)
		eqUint(t, "provider payout", payout, 29_250)
		eqUint(t, "all claims paid", pamm.GetMarket(market).CollateralLocked, 0)
		testing.SetRealm(testing.NewUserRealm(alice()))
		pamm.SetResolverFeeBps(cross(cur), 0)
	}
}
