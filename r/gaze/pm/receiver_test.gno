package pm

import (
	"chain"
	"chain/banker"
	"crypto/bech32"
	"strings"
	"testing"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// Buy, sell and claim must check the destination before any shares or coins
// move. IsValid also accepts uppercase and bech32m representations of Bob's
// address, but neither is the spelling used for his account.
func TestTradesAndClaimsCheckTheReceiver(cur realm, t *testing.T) {
	resetRealm()
	settled := resolvedPot(cur, t, "Receiver of a claim")
	testing.SetRealm(testing.NewUserRealm(alice()))
	open, openNo := CreateMarket(cross(cur), "Receiver of a buy", alice(), nowUnix()+3600, false)

	_, data, err := bech32.Decode(bob().String())
	if err != nil {
		t.Fatalf("decode bob: %v", err)
	}
	bech32m, _ := bech32.EncodeM("g", data)
	fund(1_000)
	for _, bad := range []address{"", "g1typo", address(strings.ToUpper(bob().String())), address(bech32m)} {
		label := " to " + bad.String()
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "BuyYes"+label, "VALIDATION invalid receiver address", func() {
			BuyYes(cross(cur), open, 1_000, bad)
		})
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "BuyNo"+label, "VALIDATION invalid receiver address", func() {
			BuyNo(cross(cur), open, 1_000, bad)
		})
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "SellYes"+label, "VALIDATION invalid receiver address", func() {
			SellYes(cross(cur), open, 1_000, bad)
		})
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "Claim"+label, "VALIDATION invalid receiver address", func() {
			Claim(cross(cur), settled, bad)
		})
		if len(GetUserMarkets(bad, 0, 10)) != 0 {
			t.Fatalf("a position was recorded for %s", bad.String())
		}
	}
	testing.SetOriginSend(chain.NewCoins())
	if !GetMarket(open).Pot.IsZero() || !shares.TotalSupply(open).IsZero() || !shares.TotalSupply(openNo).IsZero() ||
		GetMarket(settled).Pot.String() != "100000" || shares.BalanceOf(alice(), settled).String() != "100000" {
		t.Fatal("a refused destination moved collateral or shares")
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(1_000)
	BuyYes(cross(cur), open, 1_000, bob())
	fund(1_000)
	BuyNo(cross(cur), open, 1_000, bob())
	testing.SetOriginSend(chain.NewCoins())
	bank := banker.NewReadonlyBanker()
	before := bank.GetCoin(bob(), Denom)
	_, payout := Claim(cross(cur), settled, bob())
	if shares.BalanceOf(bob(), open).String() != "1000" || shares.BalanceOf(bob(), openNo).String() != "1000" ||
		len(GetUserMarkets(bob(), 0, 10)) != 1 || payout.String() != "100000" ||
		bank.GetCoin(bob(), Denom)-before != 100_000 {
		t.Fatal("bob did not receive the shares and the payout sent to him")
	}
}
