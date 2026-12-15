package pm

import (
	"chain"
	"chain/runtime"
	"fmt"
	"strings"
	"testing"
)

// mustAbortWith checks that fn aborts with a message that contains want.
func mustAbortWith(t *testing.T, label, want string, fn func()) {
	t.Helper()
	exc := revive(fn)
	if exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
	if msg := fmt.Sprintf("%v", exc); !strings.Contains(msg, want) {
		t.Fatalf("%s: aborted with %q, want %q", label, msg, want)
	}
}

// buyNested calls BuyYes from a named function, so the call is not the entry
// of the message.
func buyNested(cur realm, marketId string, amount int64, to address) {
	BuyYes(cross(cur), marketId, amount, to)
}

// resolvedPot has Alice buy 100,000 YES in a market that then resolves YES,
// so the realm owes her the pot until she claims.
var resolvedPot = func(cur realm, t *testing.T, desc string) string {
	testing.SetRealm(testing.NewUserRealm(alice()))
	market, _ := CreateMarket(cross(cur), desc, alice(), nowUnix()+3600, true)
	fund(100_000)
	BuyYes(cross(cur), market, 100_000, alice())
	testing.SetOriginSend(chain.NewCoins())
	CloseMarket(cross(cur), market)
	Resolve(cross(cur), market, true)
	return market
}

// The review's reproduction: Bob buys without paying and sells back, which
// took the pot Alice won.
func TestUnpaidBuyCannotTakeAResolvedPot(cur realm, t *testing.T) {
	resetRealm()
	a := resolvedPot(cur, t, "Resolved pot")

	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	b, _ := CreateMarket(cross(cur), "Attacker", bob(), nowUnix()+3600, true)
	mustAbortWith(t, "unpaid BuyYes", "exactly the collateral", func() {
		BuyYes(cross(cur), b, 100_000, bob())
	})
	mustAbortWith(t, "unpaid BuyNo", "exactly the collateral", func() {
		BuyNo(cross(cur), b, 100_000, bob())
	})
	if got := realmBalance(); got != 100_000 {
		t.Fatalf("pm balance: %d", got)
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, payout := Claim(cross(cur), a, alice())
	if payout.String() != "100000" {
		t.Fatalf("Alice's payout: %s", payout.String())
	}
}

// requireBacked counts what resolved markets still owe their winners. Here
// the message reports coins that never reached the realm, so only the pot
// Alice won is there, and the buy must not draw on it.
func TestBuyMustNotDrawOnAResolvedPot(cur realm, t *testing.T) {
	resetRealm()
	resolvedPot(cur, t, "Owed pot")
	testing.SetRealm(testing.NewUserRealm(bob()))
	b, _ := CreateMarket(cross(cur), "Short buy", bob(), nowUnix()+3600, true)
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 1_000)))
	mustAbortWith(t, "buy against the resolved pot", "collateral not sent", func() {
		BuyYes(cross(cur), b, 1_000, bob())
	})
	testing.SetOriginSend(chain.NewCoins())
}

// A buy is paid only by a direct user call that sends exactly the amount in
// the collateral denom, as the entry of the message.
func TestBuyChecksThePayment(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	market, _ := CreateMarket(cross(cur), "Paid buys", alice(), nowUnix()+3600, true)
	testing.IssueCoins(pmAddr(), chain.NewCoins(chain.NewCoin(Denom, 1_000)))
	paid := chain.NewCoins(chain.NewCoin(Denom, 1_000))

	testing.SetRealm(runtime.NewRealm(bob(), "gno.land/e/"+bob().String()+"/run"))
	testing.SetOriginSend(paid)
	mustAbortWith(t, "buy from a script", "direct user call", func() {
		BuyYes(cross(cur), market, 1_000, bob())
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 1_001)))
	mustAbortWith(t, "buy paying more", "exactly the collateral", func() {
		BuyNo(cross(cur), market, 1_000, bob())
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 1_000), chain.NewCoin("uatom", 1)))
	mustAbortWith(t, "buy with another coin", "other than the collateral", func() {
		BuyYes(cross(cur), market, 1_000, bob())
	})
	testing.SetOriginSend(paid)
	mustAbortWith(t, "nested buy", "invalid non-origin call", func() {
		buyNested(cur, market, 1_000, bob())
	})
	testing.SetOriginSend(chain.NewCoins())
}

// MsgCall passes amounts as int64, and a negative one aborts before any
// payment check.
func TestBuyRejectsANegativeAmount(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	market, _ := CreateMarket(cross(cur), "Negative buy", alice(), nowUnix()+3600, true)
	testing.SetOriginSend(chain.NewCoins())
	mustAbortWith(t, "negative BuyYes", "VALIDATION amount is negative", func() {
		BuyYes(cross(cur), market, -1, alice())
	})
	mustAbortWith(t, "negative BuyNo", "VALIDATION amount is negative", func() {
		BuyNo(cross(cur), market, -1_000, alice())
	})
}
