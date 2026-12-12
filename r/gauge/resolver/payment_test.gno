package resolver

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

// seedNested calls a seeding constructor from a named function, so the call is
// not the entry of the message.
func seedNested(cur realm, desc string, seed int64) {
	CreateNumericMarketAndSeed(cross(cur), desc, GTE, "1", nowUnix()+7200, 0, false,
		seed, "30")
}

// The review's reproduction: coins sit in the resolver realm, and Bob seeds a
// market with them without sending any.
func TestUnpaidSeedCannotSpendResolverCoins(cur realm, t *testing.T) {
	resetRealm()
	testing.IssueCoins(resolverAddr(), chain.NewCoins(chain.NewCoin(Denom, 200_000)))
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	mustAbortWith(t, "unpaid seed", "exactly the collateral", func() {
		CreateNumericMarketAndSeed(cross(cur), "Unpaid seed", GTE, "1", nowUnix()+7200, 0,
			false, 200_000, "30")
	})
	mustAbortWith(t, "unpaid seed and buy", "exactly the collateral", func() {
		CreateRatioMarketSeedAndBuy(cross(cur), "Unpaid buy", GT, "2", nowUnix()+7200, 0,
			false, 100_000, true, 1_000, "30")
	})
	if got := coinOf(resolverAddr()); got != 200_000 {
		t.Fatalf("resolver balance: %d", got)
	}
}

// The constructors take only a direct user call that sends exactly the seed
// plus the buy, in the collateral denom, as the entry of the message.
func TestSeedChecksThePayment(cur realm, t *testing.T) {
	resetRealm()
	testing.IssueCoins(resolverAddr(), chain.NewCoins(chain.NewCoin(Denom, 11_000)))

	testing.SetRealm(runtime.NewRealm(bob(), "gno.land/e/"+bob().String()+"/run"))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 10_000)))
	mustAbortWith(t, "seed from a script", "direct user call", func() {
		CreateRatioMarketAndSeed(cross(cur), "Script seed", GT, "2", nowUnix()+7200, 0,
			false, 10_000, "30")
	})

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "seed and buy paying the seed only", "exactly the collateral", func() {
		CreateNumericMarketSeedAndBuy(cross(cur), "Seed only", GTE, "1", nowUnix()+7200, 0,
			false, 10_000, true, 1_000, "30")
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 10_001)))
	mustAbortWith(t, "seed paying more", "exactly the collateral", func() {
		CreateRatioMarketAndSeed(cross(cur), "Overpaid seed", GT, "2", nowUnix()+7200, 0,
			false, 10_000, "30")
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 10_000), chain.NewCoin("uatom", 1)))
	mustAbortWith(t, "seed with another coin", "other than the collateral", func() {
		CreateRatioMarketAndSeed(cross(cur), "Other coin", GT, "2", nowUnix()+7200, 0,
			false, 10_000, "30")
	})
	if got := coinOf(resolverAddr()); got != 11_000 {
		t.Fatalf("resolver balance after refused calls: %d", got)
	}

	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 11_000)))
	_, bought := CreateNumericMarketSeedAndBuy(cross(cur), "Paid", GTE, "1",
		nowUnix()+7200, 0, false, 10_000, true, 1_000, "30")
	if bought.IsZero() || coinOf(resolverAddr()) != 0 {
		t.Fatalf("paid seed and buy: bought %s, resolver %d", bought.String(), coinOf(resolverAddr()))
	}

	// The origin check runs last, and the chain reverts the whole message when
	// it fails. revive does not revert, so only the abort is checked here.
	testing.IssueCoins(resolverAddr(), chain.NewCoins(chain.NewCoin(Denom, 10_000)))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 10_000)))
	mustAbortWith(t, "nested seed", "invalid non-origin call", func() {
		seedNested(cur, "Nested seed", 10_000)
	})
	testing.SetOriginSend(chain.NewCoins())
}

// MsgCall passes thresholds as decimal strings and amounts as int64. A
// threshold that does not parse or a negative amount aborts before payment.
func TestConstructorsValidateMsgCallArguments(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins())
	for _, bad := range []string{"", "-1", "1.5", "12abc"} {
		mustAbortWith(t, "threshold "+bad, "VALIDATION invalid decimal", func() {
			CreateNumericMarketAndSeed(cross(cur), "Bad threshold", GTE, bad, nowUnix()+7200, 0,
				false, 10_000, "30")
		})
	}
	mustAbortWith(t, "ratio threshold", "VALIDATION invalid decimal", func() {
		CreateRatioMarketSeedAndBuy(cross(cur), "Bad ratio", GT, "two", nowUnix()+7200, 0,
			false, 10_000, true, 1_000, "30")
	})
	mustAbortWith(t, "negative seed", "VALIDATION seed is negative", func() {
		CreateRatioMarketAndSeed(cross(cur), "Negative seed", GT, "2", nowUnix()+7200, 0,
			false, -10_000, "30")
	})
	mustAbortWith(t, "negative buy", "VALIDATION collateral is negative", func() {
		CreateNumericMarketSeedAndBuy(cross(cur), "Negative buy", GTE, "1", nowUnix()+7200, 0,
			false, 10_000, true, -1, "30")
	})
	if MarketCount() != 0 {
		t.Fatalf("refused calls created %d markets", MarketCount())
	}
}
