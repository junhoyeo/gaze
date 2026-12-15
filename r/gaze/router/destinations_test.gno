package router

import (
	"chain"
	"crypto/bech32"
	"strconv"
	"strings"
	"testing"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// A MsgCall passes every address argument as a string that nothing checks. An
// entry that pays, refunds, moves shares to or records a position for an
// address argument checks it before anything moves. Where an empty destination
// is the caller, any other must be canonical (errors.ReceiverOrCaller), and a
// required destination must be canonical (errors.RequireAddress).

// invalidReceivers returns a typo and the upper case and bech32m spellings of
// Dave's address, which address.IsValid accepts. No call comes from any of
// them.
func invalidReceivers(t *testing.T) []address {
	t.Helper()
	_, data, err := bech32.Decode(dave().String())
	if err != nil {
		t.Fatalf("decode dave: %v", err)
	}
	bech32m, err := bech32.EncodeM("g", data)
	if err != nil {
		t.Fatalf("encode dave: %v", err)
	}
	return []address{"g1typo", address(strings.ToUpper(dave().String())), address(bech32m)}
}

// holdings lists an account's coins, its shares of both sides and of the
// market's pool, and its vault position.
func holdings(market string, who address) string {
	yes, no, claimable := PositionOf(market, who)
	return strconv.FormatInt(coinBalanceOf(who), 10) + " " + shares.BalanceOf(who, market).String() + " " +
		shares.BalanceOf(who, pamm.GetMarket(market).NoId).String() + " " +
		shares.BalanceOf(who, amm.LpId(poolOf(market))).String() + " " +
		yes.String() + " " + no.String() + " " + claimable.String()
}

// movable lists what a call of who could move in a market: the holdings of
// who and of the router, and the vault.
func movable(market string, who address) string {
	yes, no, budget := VaultState(market)
	return holdings(market, who) + "; " + holdings(market, routerAddr()) + "; " +
		yes.String() + " " + no.String() + " " + budget.String()
}

// TestEntriesRefuseAnInvalidDestinationBeforeAnythingMoves calls each entry
// whose empty destination is the caller. Each call would succeed for a
// canonical destination: Bob's aged YES deposit has sale proceeds to claim,
// Carol holds both sides, and the vault and the pool fill buys and sales. For
// each invalid spelling the call aborts with the receiver check, and the
// holdings of the caller and of the router and the vault stay as they were,
// although revive keeps whatever a call moved before it aborted. The same call
// then pays a new canonical account.
func TestEntriesRefuseAnInvalidDestinationBeforeAnythingMoves(cur realm, t *testing.T) {
	resetRealm()
	market := pricedMarket(cur, t, "Invalid destinations")
	depositSide(cur, bob(), market, true, 10_000)
	pay(cur, alice(), 1_000)
	Buy(cross(cur), market, true, 1_000, 0, alice())
	if _, _, proceeds := PositionOf(market, bob()); proceeds.IsZero() {
		t.Fatal("the vault sold none of Bob's deposit")
	}
	ageDeposit(market, bob())
	splitFor(cur, carol(), market, 10_000)

	entries := []struct {
		name string
		who  address
		paid bool
		call func(to address)
	}{
		{"WithdrawFromVault", bob(), false, func(to address) {
			WithdrawFromVault(cross(cur), market, true, 1_000, to)
		}},
		{"WithdrawFromVaultWithDeadline", bob(), false, func(to address) {
			WithdrawFromVaultWithDeadline(cross(cur), market, true, 1_000, to, nowUnix()+60)
		}},
		{"ClaimProceeds", bob(), false, func(to address) {
			ClaimProceeds(cross(cur), market, to)
		}},
		{"DepositToVault", carol(), false, func(to address) {
			DepositToVault(cross(cur), market, false, 1_000, to)
		}},
		{"DepositToVaultWithDeadline", carol(), false, func(to address) {
			DepositToVaultWithDeadline(cross(cur), market, false, 1_000, to, nowUnix()+60)
		}},
		{"Sell", carol(), false, func(to address) {
			Sell(cross(cur), market, true, 1_000, 0, to)
		}},
		{"SellWithSweep", carol(), false, func(to address) {
			SellWithSweep(cross(cur), market, true, 1_000, 0, 0, to, 0)
		}},
		{"Buy", carol(), true, func(to address) {
			Buy(cross(cur), market, true, 1_000, 0, to)
		}},
		{"BuyWithSweep", carol(), true, func(to address) {
			BuyWithSweep(cross(cur), market, true, 1_000, 0, 0, to, 0)
		}},
		{"MintAndVault", carol(), true, func(to address) {
			MintAndVault(cross(cur), market, 1_000, true, to)
		}},
		{"MintAndSellOther", carol(), true, func(to address) {
			MintAndSellOther(cross(cur), market, 1_000, true, 0, to, 0)
		}},
		{"ProvideLiquidity", carol(), true, func(to address) {
			ProvideLiquidity(cross(cur), market, 1_000, 0, 0, 0, 0, 0, to, 0)
		}},
	}
	invalid := invalidReceivers(t)
	for i, e := range entries {
		for _, bad := range invalid {
			testing.SetRealm(testing.NewUserRealm(e.who))
			testing.SetOriginSend(chain.NewCoins())
			if e.paid {
				fundRouter(1_000)
			}
			before := movable(market, e.who)
			mustAbortWith(t, e.name+" to "+bad.String(), "VALIDATION invalid receiver address", func() {
				e.call(bad)
			})
			if after := movable(market, e.who); after != before {
				t.Fatalf("%s to %s changed [%s] to [%s]", e.name, bad.String(), before, after)
			}
		}
		to := testutils.TestAddress("destination " + strconv.Itoa(i))
		empty := holdings(market, to)
		testing.SetRealm(testing.NewUserRealm(e.who))
		testing.SetOriginSend(chain.NewCoins())
		if e.paid {
			fundRouter(1_000)
		}
		e.call(to)
		if holdings(market, to) == empty {
			t.Fatalf("%s paid nothing to a canonical destination", e.name)
		}
	}
	testing.SetOriginSend(chain.NewCoins())
}

// TestSeededBootstrapNeedsACanonicalDestination covers BootstrapMarket, which
// mints the LP tokens of its seed to its destination. A seeded bootstrap
// refuses an empty destination and each invalid spelling before it creates the
// market or moves the seed, and pays a canonical one. A bootstrap without a
// seed moves nothing, so it does not read the destination.
func TestSeededBootstrapNeedsACanonicalDestination(cur realm, t *testing.T) {
	resetRealm()
	const desc = "Seed destinations"
	market := pamm.GetMarketId(alice(), desc, alice(), Denom)
	for _, bad := range append([]address{""}, invalidReceivers(t)...) {
		pay(cur, alice(), 100_000)
		before := routerBalance()
		mustAbortWith(t, "seeded bootstrap to "+bad.String(), "VALIDATION invalid receiver address", func() {
			BootstrapMarket(cross(cur), desc, alice(), nowUnix()+86400, false, "30", 100_000, bad)
		})
		if pamm.MarketById(market) || routerBalance() != before {
			t.Fatalf("the bootstrap to %q created the market or moved its seed", bad.String())
		}
	}
	to := testutils.TestAddress("seed destination")
	pay(cur, alice(), 100_000)
	BootstrapMarket(cross(cur), desc, alice(), nowUnix()+86400, false, "30", 100_000, to)
	if shares.BalanceOf(to, amm.LpId(poolOf(market))).IsZero() {
		t.Fatal("the LP tokens of the seed did not reach the destination")
	}
	testing.SetOriginSend(chain.NewCoins())
	id, _ := BootstrapMarket(cross(cur), "Unseeded destination", alice(), nowUnix()+86400, false, "30", 0,
		address(""))
	if !IsBootstrapped(id) {
		t.Fatal("a bootstrap without a seed was refused")
	}
}
