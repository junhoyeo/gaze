package pamm

import (
	"testing"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// unclaimedWinnings has Alice split 500,000 in a market that resolves YES, so
// the realm owes her 500,000 until she claims. The share ledger keeps its
// balances between tests, so every test names its own markets.
var unclaimedWinnings = func(cur realm, t *testing.T, desc string) string {
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), desc, alice(), CollateralUgnot, nowUnix()+5, false)
	fund(cur, t, 500_000)
	Split(cross(cur), marketId, 500_000, alice())
	noFunds()
	testing.SkipHeights(2)
	Resolve(cross(cur), marketId, true)
	return marketId
}

// aliceClaims checks that Alice is paid her 500,000 in full.
var aliceClaims = func(cur realm, t *testing.T, marketId string) {
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, payout := Claim(cross(cur), marketId, alice())
	eqUint(t, "alice's winnings", payout, 500_000)
}

// The first reproduction of the review: Bob split the 500,000 that Alice won,
// in his own market and without paying, merged the pair for coins, and
// Alice's claim then aborted with "reserve below payout". A deployment realm
// cannot mint against her winnings either.
func TestUnclaimedWinningsAreNotSplittable(cur realm, t *testing.T) {
	resetRealm()
	a := unclaimedWinnings(cur, t, "Winnings owed after a split")
	if free := FreeReserve(CollateralUgnot); free != 0 {
		t.Fatalf("the unclaimed winnings left %d of free reserve", free)
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	bobBefore := coinOf(bob())
	b, _ := CreateMarket(cross(cur), "Split against the winnings", bob(), CollateralUgnot,
		nowUnix()+7200, false)
	mustAbortWith(t, "unpaid split", "exactly the collateral", func() {
		Split(cross(cur), b, 500_000, bob())
	})
	if gained := coinOf(bob()) - bobBefore; gained != 0 {
		t.Fatalf("bob gained %d", gained)
	}
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	mustAbortWith(t, "uncredited split of a deployment realm", "collateral not deposited", func() {
		Split(cross(cur), b, 500_000, bob())
	})
	aliceClaims(cur, t, a)
}

// The same theft through BuyYes, which splits inside the realm and swaps the
// NO leg in Bob's pool.
func TestUnpaidBuyCannotTakeUnclaimedWinnings(cur realm, t *testing.T) {
	resetRealm()
	a := unclaimedWinnings(cur, t, "Winnings owed after a buy")

	testing.SetRealm(testing.NewUserRealm(bob()))
	b, _ := CreateMarket(cross(cur), "Buy against the winnings", bob(), CollateralUgnot,
		nowUnix()+7200, false)
	seedLiquidity(cur, t, b, 1_000_000, "30")
	noFunds()
	mustAbortWith(t, "unpaid BuyYes", "exactly the collateral", func() {
		BuyYes(cross(cur), b, 100_000, 0, 0, "30", bob(), 0)
	})
	if !shares.BalanceOf(bob(), b).IsZero() {
		t.Fatal("bob received YES shares")
	}
	aliceClaims(cur, t, a)
}

// The same theft through CreateMarketAndSeed, which puts the split into the
// pool of Bob's new market. Removing the liquidity would then pay Bob in coins.
func TestUnpaidSeedCannotTakeUnclaimedWinnings(cur realm, t *testing.T) {
	resetRealm()
	a := unclaimedWinnings(cur, t, "Winnings owed after a seed")

	testing.SetRealm(testing.NewUserRealm(bob()))
	noFunds()
	mustAbortWith(t, "unpaid CreateMarketAndSeed", "exactly the collateral", func() {
		CreateMarketAndSeed(cross(cur), "Seed against the winnings", bob(), CollateralUgnot,
			nowUnix()+7200, false, 500_000, "30", 0, bob(), 0)
	})
	aliceClaims(cur, t, a)
}

// The second reproduction of the review: Alice deposited, and Bob split and
// merged her deposit before she spent it. A payment now arrives with the call
// that spends it. Coins that reach the realm any other way never enter the
// reserve, so nobody can mint against them.
func TestPaymentIsNotSharedReserve(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	a, _ := CreateMarket(cross(cur), "Paid in the same call", alice(), CollateralUgnot,
		nowUnix()+7200, false)
	fund(cur, t, 300_000)
	noFunds()

	testing.SetRealm(testing.NewUserRealm(bob()))
	b, _ := CreateMarket(cross(cur), "Mint against another payment", bob(), CollateralUgnot,
		nowUnix()+7200, false)
	mustAbortWith(t, "unpaid split", "exactly the collateral", func() {
		Split(cross(cur), b, 300_000, bob())
	})
	mustAbortWith(t, "unpaid BuyYes", "exactly the collateral", func() {
		BuyYes(cross(cur), b, 300_000, 0, 0, "30", bob(), 0)
	})
	mustAbortWith(t, "unpaid CreateMarketAndSeed", "exactly the collateral", func() {
		CreateMarketAndSeed(cross(cur), "Seed against another payment", bob(), CollateralUgnot,
			nowUnix()+7200, false, 300_000, "30", 0, bob(), 0)
	})
	if got := ReserveOf(CollateralUgnot); got != 0 {
		t.Fatalf("reserve: %d", got)
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(cur, t, 300_000)
	Split(cross(cur), a, 300_000, alice())
	noFunds()
	eqUint(t, "alice's market locked", GetMarket(a).CollateralLocked, 300_000)
	if got := ReserveOf(CollateralUgnot); got != 300_000 {
		t.Fatalf("reserve: %d", got)
	}
	if free := FreeReserve(CollateralUgnot); free != 0 {
		t.Fatalf("free reserve: %d", free)
	}
}
