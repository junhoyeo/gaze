package router

import (
	"chain"
	"testing"

	"gno.land/p/gauge/math"
)

// leavePendingOnly gives the provider a deposit on one side, lets a buyer take
// part of it, and withdraws the rest, so the provider ends with collateral
// pending on that side and no deposit.
var leavePendingOnly = func(cur realm, t *testing.T, market string, who address, isYes bool) {
	t.Helper()
	depositSide(cur, who, market, isYes, 100_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(20_000)
	Buy(cross(cur), market, isYes, math.I64(20_000), zero(), alice())
	testing.SetOriginSend(chain.NewCoins())
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	WithdrawFromVault(cross(cur), market, isYes, math.I64(100_000), who)
	yesUnits, noUnits, pending := PositionOf(market, who)
	if !yesUnits.IsZero() || !noUnits.IsZero() || pending.IsZero() {
		t.Fatal("the provider should hold only pending collateral")
	}
}

// depositsForBobAbort checks that Carol cannot credit Bob with a deposit by any
// of the entries that take a receiver. The mint fallback of Buy is checked
// where the market would mint; the result reports whether it was.
var depositsForBobAbort = func(cur realm, t *testing.T, market string) bool {
	t.Helper()
	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	mustAbort(t, "DepositToVault for Bob", func() {
		DepositToVault(cross(cur), market, true, math.I64(1_000), bob())
	})
	mustAbort(t, "Multicall deposit for Bob", func() {
		Multicall(cross(cur), []Op{{Kind: "deposit", MarketId: market, BuyYes: false,
			Amount: math.I64(1_000)}}, bob())
	})
	fundRouter(1_000)
	mustAbort(t, "MintAndVault for Bob", func() {
		MintAndVault(cross(cur), market, math.I64(1_000), true, bob())
	})
	mustAbort(t, "ProvideLiquidity for Bob", func() {
		ProvideLiquidity(cross(cur), market, math.I64(1_000), zero(), math.I64(1_000), zero(),
			zero(), zero(), bob(), 0)
	})
	minted := false
	for _, buyYes := range []bool{true, false} {
		if QuoteBootstrapBuy(market, buyYes, math.I64(1_000)).Source != "mint" {
			continue
		}
		minted = true
		fundRouter(1_000)
		mustAbort(t, "Buy through the mint fallback for Bob", func() {
			Buy(cross(cur), market, buyYes, math.I64(1_000), zero(), bob())
		})
	}
	testing.SetOriginSend(chain.NewCoins())
	return minted
}

func TestThirdPartyCannotDepositForAReceiverWithAPosition(cur realm, t *testing.T) {
	for _, isYes := range []bool{true, false} {
		resetRealm()
		// A receiver with a deposit on one side.
		market := bootstrap(cur, t, "Receiver with a deposit "+boolString(isYes), 0)
		depositSide(cur, bob(), market, isYes, 50_000)
		minted := depositsForBobAbort(cur, t, market)

		// A receiver whose only position is pending collateral. A deposit for it
		// would restart the cooldown that its claim waits for.
		market = bootstrap(cur, t, "Receiver with pending "+boolString(isYes), 0)
		leavePendingOnly(cur, t, market, bob(), isYes)
		if !depositsForBobAbort(cur, t, market) && !minted {
			t.Fatal("no market reached the mint fallback")
		}
		if WithdrawCooldownRemaining(market, bob()) != 0 {
			t.Fatal("a rejected deposit restarted the receiver's cooldown")
		}
		_, _, pending := PositionOf(market, bob())
		testing.SetRealm(testing.NewUserRealm(bob()))
		if claimed := ClaimProceeds(cross(cur), market, bob()); !claimed.Eq(pending) {
			t.Fatalf("claimed %s of %s pending", claimed.String(), pending.String())
		}
	}
}

func TestDepositForAFreshReceiverStartsItsCooldown(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Fresh receiver", 0)
	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	DepositToVault(cross(cur), market, true, math.I64(4_000), dave())
	if WithdrawCooldownRemaining(market, dave()) != WithdrawCooldown {
		t.Fatalf("cooldown: %d", WithdrawCooldownRemaining(market, dave()))
	}
	yesUnits, _, _ := PositionOf(market, dave())
	eqUint(t, "receiver's deposit", yesUnits, 4_000)
	// Dave now has a position, so Carol cannot add to it.
	mustAbort(t, "second deposit for Dave", func() {
		DepositToVault(cross(cur), market, true, math.I64(1_000), dave())
	})
	testing.SetRealm(testing.NewUserRealm(dave()))
	mustAbort(t, "withdraw inside the cooldown", func() {
		WithdrawFromVault(cross(cur), market, true, math.I64(4_000), dave())
	})
	ageDeposit(market, dave())
	out, _ := WithdrawFromVault(cross(cur), market, true, math.I64(4_000), dave())
	eqUint(t, "receiver's withdrawal", out, 4_000)
}

func TestReceiverMayAddToItsOwnPosition(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Own deposit", 0)
	leavePendingOnly(cur, t, market, bob(), false)
	_, _, pending := PositionOf(market, bob())
	splitFor(cur, bob(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), market, true, math.I64(3_000), bob())
	DepositToVault(cross(cur), market, true, math.I64(2_000), address(""))
	if WithdrawCooldownRemaining(market, bob()) != WithdrawCooldown {
		t.Fatal("an own deposit did not restart the cooldown")
	}
	yesUnits, _, after := PositionOf(market, bob())
	eqUint(t, "own deposits", yesUnits, 5_000)
	if !after.Eq(pending) {
		t.Fatal("an own deposit changed the pending collateral")
	}
}
