package gaspm

import (
	"chain"
	"chain/banker"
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

func factoryBalance() int64 {
	return banker.NewReadonlyBanker().GetCoin(factoryAddr(), Denom)
}

// buyNested calls a create-and-buy constructor from a named function, so the
// call is not the entry of the message.
func buyNested(cur realm, desc string, seed, collateral int64) {
	CreateRangeMarketAndBuy(cross(cur), desc, "5", "500", 2, nowUnix()+3600,
		seed, true, collateral, "30")
}

// The review's reproduction: the factory holds the owner's reserve, and Bob
// seeds and buys with it without sending any coins.
func TestUnpaidCreateAndBuyCannotSpendTheFactory(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})
	testing.IssueCoins(factoryAddr(), chain.NewCoins(chain.NewCoin(Denom, 100_000)))
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	mustAbortWith(t, "unpaid create and buy", "exactly the collateral", func() {
		CreateMarketAndBuy(cross(cur), "Unpaid buy", GTE, "10", "0", 2,
			nowUnix()+3600, 50_000, true, 1_000, "30")
	})
	mustAbortWith(t, "unpaid window create and buy", "exactly the collateral", func() {
		CreateWindowMarketAndBuy(cross(cur), "Unpaid window", GTE, "10", 2,
			nowUnix()+3600, 0, true, 1_000, "30")
	})
	if got := factoryBalance(); got != 100_000 {
		t.Fatalf("factory balance: %d", got)
	}
	// The owner can still withdraw the reserve, and nobody else can.
	mustAbortWith(t, "withdraw by Bob", "not the owner", func() {
		Withdraw(cross(cur), bob(), 100_000)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	Withdraw(cross(cur), alice(), 100_000)
	if got := factoryBalance(); got != 0 {
		t.Fatalf("factory balance after the owner withdrew: %d", got)
	}
}

// The constructors take only a direct user call that sends exactly the seed
// plus the buy, in the collateral denom, as the entry of the message.
func TestCreateAndBuyChecksThePayment(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})
	testing.IssueCoins(factoryAddr(), chain.NewCoins(chain.NewCoin(Denom, 11_000)))

	testing.SetRealm(runtime.NewRealm(bob(), "gno.land/e/"+bob().String()+"/run"))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 11_000)))
	mustAbortWith(t, "create and buy from a script", "direct user call", func() {
		CreateWindowRangeMarketAndBuy(cross(cur), "Script buy", "5", "500", 2,
			nowUnix()+3600, 10_000, true, 1_000, "30")
	})

	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 10_000)))
	mustAbortWith(t, "paying the seed only", "exactly the collateral", func() {
		CreateRangeMarketAndBuy(cross(cur), "Seed only", "5", "500", 2,
			nowUnix()+3600, 10_000, true, 1_000, "30")
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 11_001)))
	mustAbortWith(t, "paying more than the seed and the buy", "exactly the collateral", func() {
		CreateRangeMarketAndBuy(cross(cur), "Overpaid", "5", "500", 2,
			nowUnix()+3600, 10_000, true, 1_000, "30")
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 11_000), chain.NewCoin("uatom", 1)))
	mustAbortWith(t, "paying with another coin", "other than the collateral", func() {
		CreateRangeMarketAndBuy(cross(cur), "Other coin", "5", "500", 2,
			nowUnix()+3600, 10_000, true, 1_000, "30")
	})
	if got := factoryBalance(); got != 11_000 {
		t.Fatalf("factory balance after refused calls: %d", got)
	}

	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 11_000)))
	_, bought := CreateRangeMarketAndBuy(cross(cur), "Paid", "5", "500", 2,
		nowUnix()+3600, 10_000, true, 1_000, "30")
	if bought.IsZero() || factoryBalance() != 0 {
		t.Fatalf("paid create and buy: bought %s, factory %d", bought.String(), factoryBalance())
	}

	// The origin check runs last, and the chain reverts the whole message when
	// it fails. revive does not revert, so only the abort is checked here.
	testing.IssueCoins(factoryAddr(), chain.NewCoins(chain.NewCoin(Denom, 11_000)))
	mustAbortWith(t, "nested create and buy", "invalid non-origin call", func() {
		buyNested(cur, "Nested", 10_000, 1_000)
	})
	testing.SetOriginSend(chain.NewCoins())
}

// MsgCall passes thresholds and bounds as decimal strings and amounts as
// int64. A bound that does not parse or a negative amount aborts.
func TestCreateAndBuyValidatesMsgCallArguments(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	before := MarketCount()
	for _, bad := range []string{"", "-10", "10.5", "1e"} {
		mustAbortWith(t, "threshold "+bad, "VALIDATION invalid decimal", func() {
			CreateMarketAndBuy(cross(cur), "Bad threshold", GTE, bad, "0", 2,
				nowUnix()+3600, 0, true, 1_000, "30")
		})
	}
	mustAbortWith(t, "upper", "VALIDATION invalid decimal", func() {
		CreateRangeMarketAndBuy(cross(cur), "Bad upper", "5", "high", 2, nowUnix()+3600,
			0, true, 1_000, "30")
	})
	mustAbortWith(t, "lower", "VALIDATION invalid decimal", func() {
		CreateWindowRangeMarketAndBuy(cross(cur), "Bad lower", "low", "500", 2, nowUnix()+3600,
			0, true, 1_000, "30")
	})
	mustAbortWith(t, "window threshold", "VALIDATION invalid decimal", func() {
		CreateWindowMarketAndBuy(cross(cur), "Bad window", GTE, "ten", 2,
			nowUnix()+3600, 0, true, 1_000, "30")
	})
	mustAbortWith(t, "negative seed", "VALIDATION seed is negative", func() {
		CreateMarketAndBuy(cross(cur), "Negative seed", GTE, "10", "0", 2,
			nowUnix()+3600, -50_000, true, 1_000, "30")
	})
	mustAbortWith(t, "negative buy", "VALIDATION collateral is negative", func() {
		CreateWindowMarketAndBuy(cross(cur), "Negative buy", GTE, "10", 2,
			nowUnix()+3600, 0, true, -1_000, "30")
	})
	if got := MarketCount(); got != before {
		t.Fatalf("refused calls created %d markets", got-before)
	}
}

func TestUnpaidWalletInputs(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddReporter(cross(cur), alice())
	mustAbortWith(t, "malformed observation", "invalid decimal", func() {
		Update(cross(cur), "1.5")
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "malformed upper bound", "invalid decimal", func() {
		CreateWindowRangeMarket(cross(cur), "Bad range", "10", "oops", 2, nowUnix()+3600)
	})
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbortWith(t, "negative reward", "negative", func() {
		SetObservationReward(cross(cur), -1)
	})
	if ObservationCount() != 0 || MarketCount() != 0 {
		t.Fatal("invalid input recorded a market or sample")
	}
}
