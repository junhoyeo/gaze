package pamm

import (
	"chain"
	"chain/runtime"
	"fmt"
	"strings"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/shares"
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

// depositNested calls Deposit from a named function, so the call is not the
// entry of the message.
func depositNested(cur realm, amount int64) {
	Deposit(cross(cur), amount)
}

// The review's reproduction: Bob deposits without paying to raise the reserve,
// then splits and merges in his own market for the collateral market A locked.
func TestUnpaidDepositCannotTakeLockedCollateral(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fund(cur, t, 500_000)
	a, _ := CreateMarket(cross(cur), "Victim market", alice(), CollateralUgnot, nowUnix()+7200, false)
	Split(cross(cur), a, math.I64(500_000), alice())
	noFunds()

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "unpaid Deposit", "exactly the collateral", func() {
		Deposit(cross(cur), 500_000)
	})
	b, _ := CreateMarket(cross(cur), "Attacker market", bob(), CollateralUgnot, nowUnix()+7200, false)
	mustFatal(t, "unbacked split", func() {
		Split(cross(cur), b, math.I64(500_000), bob())
	})
	if got := ReserveOf(CollateralUgnot); got != 500_000 {
		t.Fatalf("reserve: %d", got)
	}
	if got := coinOf(pammAddr()); got != 500_000 {
		t.Fatalf("pamm balance: %d", got)
	}
	eqUint(t, "market A locked", GetMarket(a).CollateralLocked, 500_000)
}

// Deposit takes only a direct user call that sends exactly the amount in the
// collateral denom, and only as the entry of the message.
func TestDepositChecksThePayment(cur realm, t *testing.T) {
	resetRealm()
	testing.IssueCoins(pammAddr(), chain.NewCoins(chain.NewCoin(CollateralUgnot, 10_000)))
	paid := chain.NewCoins(chain.NewCoin(CollateralUgnot, 1_000))

	testing.SetRealm(runtime.NewRealm(bob(), "gno.land/e/"+bob().String()+"/run"))
	testing.SetOriginSend(paid)
	mustAbortWith(t, "Deposit from a script", "direct user call", func() {
		Deposit(cross(cur), 1_000)
	})

	testing.SetRealm(testing.NewUserRealm(bob()))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(CollateralUgnot, 999)))
	mustAbortWith(t, "Deposit paying less", "exactly the collateral", func() {
		Deposit(cross(cur), 1_000)
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(CollateralUgnot, 1_001)))
	mustAbortWith(t, "Deposit paying more", "exactly the collateral", func() {
		Deposit(cross(cur), 1_000)
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(CollateralUgnot, 1_000),
		chain.NewCoin("uatom", 5)))
	mustAbortWith(t, "Deposit with another coin", "other than the collateral", func() {
		Deposit(cross(cur), 1_000)
	})
	if got := ReserveOf(CollateralUgnot); got != 0 {
		t.Fatalf("reserve after refused deposits: %d", got)
	}

	testing.SetOriginSend(paid)
	Deposit(cross(cur), 1_000)
	if got := ReserveOf(CollateralUgnot); got != 1_000 {
		t.Fatalf("reserve after a paid deposit: %d", got)
	}
	// The origin check runs last, and the chain reverts the whole message when
	// it fails. revive does not revert, so only the abort is checked here.
	mustAbortWith(t, "nested Deposit", "invalid non-origin call", func() {
		depositNested(cur, 1_000)
	})
	noFunds()
}

// Credit stays the path of the deployment realms, which transfer the coins in
// before the call. A user cannot use it.
func TestCreditFromADeploymentRealm(cur realm, t *testing.T) {
	resetRealm()
	testing.IssueCoins(pammAddr(), chain.NewCoins(chain.NewCoin(CollateralUgnot, 2_000)))
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "user Credit", "unauthorized credit", func() {
		Credit(cross(cur), math.I64(2_000))
	})
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	Credit(cross(cur), math.I64(2_000))
	if got := ReserveOf(CollateralUgnot); got != 2_000 {
		t.Fatalf("reserve after a credit: %d", got)
	}
}

// MsgCall passes the deposit as int64, and a negative one aborts.
func TestDepositRejectsANegativeAmount(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(bob()))
	noFunds()
	mustAbortWith(t, "negative Deposit", "VALIDATION amount is negative", func() {
		Deposit(cross(cur), -1)
	})
	if got := ReserveOf(CollateralUgnot); got != 0 {
		t.Fatalf("reserve: %d", got)
	}
}
