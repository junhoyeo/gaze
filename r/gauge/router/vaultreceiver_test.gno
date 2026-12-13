package router

import (
	"chain"
	"crypto/bech32"
	"strings"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/pamm"
)

// leavePendingOnly gives the provider a deposit on one side, lets a buyer take
// part of it, and withdraws the rest, so the provider ends with collateral
// pending on that side and no deposit.
var leavePendingOnly = func(cur realm, t *testing.T, market string, who address, isYes bool) {
	t.Helper()
	depositSide(cur, who, market, isYes, 100_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(20_000)
	Buy(cross(cur), market, isYes, 20_000, 0, alice())
	testing.SetOriginSend(chain.NewCoins())
	testing.SetRealm(testing.NewUserRealm(who))
	ageDeposit(market, who)
	WithdrawFromVault(cross(cur), market, isYes, math.I64(100_000), who)
	yesUnits, noUnits, pending := PositionOf(market, who)
	if !yesUnits.IsZero() || !noUnits.IsZero() || pending.IsZero() {
		t.Fatal("the provider should hold only pending collateral")
	}
}

// mintProbe is a buy that the pool of pricedMarket refuses under its price
// impact ceiling, so it reaches the mint path when the vault cannot fill it.
const mintProbe int64 = 100_000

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
		MintAndVault(cross(cur), market, 1_000, true, bob())
	})
	mustAbort(t, "ProvideLiquidity for Bob", func() {
		ProvideLiquidity(cross(cur), market, 1_000, 0, 1_000, 0,
			0, 0, bob(), 0)
	})
	minted := false
	for _, buyYes := range []bool{true, false} {
		if QuoteBootstrapBuy(market, buyYes, math.I64(mintProbe)).Source != "mint" {
			continue
		}
		minted = true
		fundRouter(mintProbe)
		mustAbort(t, "Buy through the mint fallback for Bob", func() {
			Buy(cross(cur), market, buyYes, mintProbe, 0, bob())
		})
	}
	testing.SetOriginSend(chain.NewCoins())
	return minted
}

func TestThirdPartyCannotDepositForAReceiverWithAPosition(cur realm, t *testing.T) {
	for _, isYes := range []bool{true, false} {
		resetRealm()
		// A receiver with a deposit on one side.
		market := pricedMarket(cur, t, "Receiver with a deposit "+boolString(isYes))
		depositSide(cur, bob(), market, isYes, 50_000)
		minted := depositsForBobAbort(cur, t, market)

		// A receiver whose only position is pending collateral. A deposit for it
		// would restart the cooldown that its claim waits for.
		market = pricedMarket(cur, t, "Receiver with pending "+boolString(isYes))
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

// A receiver that withdrew its whole deposit still holds the share-time the
// deposit supplied, which the budget rewards at the close (VAULT-SPEC D5, D6).
// A third party cannot deposit for it then either, and the views list the
// market among the receiver's positions. After the close the views report the
// reward before anything has frozen the budget (VAULT-SPEC section 6), the
// claim pays exactly that, and the receiver holds nothing more.
func TestThirdPartyCannotDepositForAReceiverWithShareTime(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrapClosable(cur, t, "Receiver with share-time", pricedSeed)
	warmUp()
	depositSide(cur, bob(), market, true, 10_000)
	pay(cur, alice(), 30_000)
	FundBudget(cross(cur), market, 30_000)
	testing.SetOriginSend(chain.NewCoins())
	testing.SkipHeights(100)
	exitSide(cur, market, bob(), true)
	if yes, no, claimable := PositionOf(market, bob()); !yes.IsZero() || !no.IsZero() || !claimable.IsZero() {
		t.Fatalf("Bob's position after the exit: %s YES, %s NO, %s", yes.String(), no.String(), claimable.String())
	}
	if active := GetUserActivePositions(bob(), 10); len(active) != 1 || active[0] != market {
		t.Fatalf("Bob's active positions: %d", len(active))
	}
	splitFor(cur, carol(), market, 10_000)
	testing.SetRealm(testing.NewUserRealm(carol()))
	mustAbortWith(t, "DepositToVault for Bob", "receiver already has a vault position", func() {
		DepositToVault(cross(cur), market, true, math.I64(1_000), bob())
	})

	// Bob alone supplied YES, so his share-time earns the whole budget.
	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), market)
	_, _, reward := PositionOf(market, bob())
	eqUint(t, "Bob's reward before the freeze", reward, 30_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	eqUint(t, "Bob's claim", ClaimProceeds(cross(cur), market, bob()), 30_000)
	if active := GetUserActivePositions(bob(), 10); len(active) != 0 {
		t.Fatal("the market stays among Bob's positions after his claim")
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
	market := pricedMarket(cur, t, "Own deposit")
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

// TestDepositForAnInvalidReceiverAborts covers the receiver of every entry that
// credits a vault deposit: DepositToVault, DepositToVaultWithDeadline, a
// Multicall deposit, MintAndVault, ProvideLiquidity and the mint fallbacks of
// Buy and BuyWithSweep. A MsgCall passes the receiver as a string that nothing
// checks, and only the owner of a deposit can withdraw it or claim what it
// earns, so a deposit credited to an address that can never act would strand
// its shares and its earnings. Each entry aborts for a typo and for the upper
// case and the bech32m spellings of Dave's address, which address.IsValid
// accepts, and no deposit is recorded. Every entry is tried, because a check
// skipped on one path alone, such as the mint fallback of BuyWithSweep, is
// caught only there.
func TestDepositForAnInvalidReceiverAborts(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Invalid receivers", 0)
	_, data, err := bech32.Decode(dave().String())
	if err != nil {
		t.Fatalf("decode dave: %v", err)
	}
	bech32m, _ := bech32.EncodeM("g", data)
	splitFor(cur, carol(), market, 10_000)
	for _, bad := range []address{"g1typo", address(strings.ToUpper(dave().String())), address(bech32m)} {
		label := " for " + bad.String()
		testing.SetRealm(testing.NewUserRealm(carol()))
		mustAbortWith(t, "DepositToVault"+label, "invalid receiver address", func() {
			DepositToVault(cross(cur), market, true, math.I64(1_000), bad)
		})
		mustAbortWith(t, "DepositToVaultWithDeadline"+label, "invalid receiver address", func() {
			DepositToVaultWithDeadline(cross(cur), market, true, math.I64(1_000), bad, nowUnix()+60)
		})
		mustAbortWith(t, "Multicall deposit"+label, "invalid receiver address", func() {
			Multicall(cross(cur), []Op{{Kind: "deposit", MarketId: market, BuyYes: false,
				Amount: math.I64(1_000)}}, bad)
		})
		// A paid entry that aborts inside revive keeps the coins it moved, so
		// each one is funded again.
		fundRouter(1_000)
		mustAbortWith(t, "MintAndVault"+label, "invalid receiver address", func() {
			MintAndVault(cross(cur), market, 1_000, true, bad)
		})
		fundRouter(1_000)
		mustAbortWith(t, "ProvideLiquidity"+label, "invalid receiver address", func() {
			ProvideLiquidity(cross(cur), market, 1_000, 1_000, 1_000, 0, 0, 0, bad, 0)
		})
		if source := QuoteBootstrapBuy(market, true, math.I64(1_000)).Source; source != "mint" {
			t.Fatalf("a buy would go to %s", source)
		}
		fundRouter(1_000)
		mustAbortWith(t, "Buy through the mint fallback"+label, "invalid receiver address", func() {
			Buy(cross(cur), market, true, 1_000, 0, bad)
		})
		fundRouter(1_000)
		mustAbortWith(t, "BuyWithSweep through the mint fallback"+label, "invalid receiver address", func() {
			BuyWithSweep(cross(cur), market, true, 1_000, 0, 0, bad, 0)
		})
		testing.SetOriginSend(chain.NewCoins())
		if HasYesDeposit(market, bad) || HasNoDeposit(market, bad) {
			t.Fatalf("a deposit was recorded%s", label)
		}
	}
	if vaultHasDeposits(market) {
		t.Fatal("the vault holds a deposit")
	}
}
