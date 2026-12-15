package pamm

import (
	"chain"
	"chain/runtime"
	"fmt"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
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

// The review's earlier reproduction: Bob raised the reserve without paying,
// then split and merged in his own market for the collateral market A locked.
func TestUnpaidSplitCannotTakeLockedCollateral(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	a, _ := CreateMarket(cross(cur), "Victim market", alice(), CollateralUgnot, nowUnix()+7200, false)
	fund(cur, t, 500_000)
	Split(cross(cur), a, 500_000, alice())
	noFunds()

	testing.SetRealm(testing.NewUserRealm(bob()))
	b, _ := CreateMarket(cross(cur), "Attacker market", bob(), CollateralUgnot, nowUnix()+7200, false)
	mustAbortWith(t, "unpaid split", "exactly the collateral", func() {
		Split(cross(cur), b, 500_000, bob())
	})
	if got := ReserveOf(CollateralUgnot); got != 500_000 {
		t.Fatalf("reserve: %d", got)
	}
	if got := coinOf(pammAddr()); got != 500_000 {
		t.Fatalf("pamm balance: %d", got)
	}
	eqUint(t, "market A locked", GetMarket(a).CollateralLocked, 500_000)
}

// callNested runs a paid call from a named function, so the call is not the
// entry of the message.
func callNested(call func()) {
	call()
}

// mint is one call of an entry point that mints and spends 10,000 of
// collateral.
type mint struct {
	name string
	call func()
}

// Each entry point that mints takes its collateral only from a direct user
// call that sends exactly the amount in ugnot, as the entry of the message,
// or from a deployment realm. Every other payment aborts before the reserve
// moves.
func TestMintsCheckThePayment(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	m, _ := CreateMarket(cross(cur), "Paid mints", alice(), CollateralUgnot, nowUnix()+3600, false)
	seedLiquidity(cur, t, m, 1_000_000, "30")
	// The realm holds the coins of every attempt, so only the payment checks
	// stop the mints.
	testing.IssueCoins(pammAddr(), chain.NewCoins(chain.NewCoin(CollateralUgnot, 100_000)))
	seeds := 0
	mints := []mint{
		{"Split", func() { Split(cross(cur), m, 10_000, bob()) }},
		{"BuyYes", func() { BuyYes(cross(cur), m, 10_000, 0, 0, "30", bob(), 0) }},
		{"BuyNo", func() { BuyNo(cross(cur), m, 10_000, 0, 0, "30", bob(), 0) }},
		{"SplitAndAddLiquidity", func() {
			SplitAndAddLiquidity(cross(cur), m, 10_000, "30", 0, 0, 0, bob(), 0)
		}},
		{"CreateMarketAndSeed", func() {
			seeds++
			CreateMarketAndSeed(cross(cur), "Paid seed "+math.FormatI64(int64(seeds)), bob(),
				CollateralUgnot, nowUnix()+3600, false, 10_000, "30", 0, bob(), 0)
		}},
	}
	paid := chain.NewCoins(chain.NewCoin(CollateralUgnot, 10_000))
	reserve := ReserveOf(CollateralUgnot)
	for _, mt := range mints {
		testing.SetRealm(runtime.NewRealm(bob(), "gno.land/e/"+bob().String()+"/run"))
		testing.SetOriginSend(paid)
		mustAbortWith(t, mt.name+" from a script", "direct user call or a deployment realm", mt.call)
		testing.SetRealm(testing.NewCodeRealm("gno.land/r/demo/other"))
		mustAbortWith(t, mt.name+" from another realm", "direct user call or a deployment realm", mt.call)

		testing.SetRealm(testing.NewUserRealm(bob()))
		noFunds()
		mustAbortWith(t, mt.name+" without coins", "exactly the collateral", mt.call)
		testing.SetOriginSend(chain.NewCoins(chain.NewCoin(CollateralUgnot, 9_999)))
		mustAbortWith(t, mt.name+" paying less", "exactly the collateral", mt.call)
		testing.SetOriginSend(chain.NewCoins(chain.NewCoin(CollateralUgnot, 10_001)))
		mustAbortWith(t, mt.name+" paying more", "exactly the collateral", mt.call)
		testing.SetOriginSend(chain.NewCoins(chain.NewCoin(CollateralUgnot, 10_000),
			chain.NewCoin("uatom", 5)))
		mustAbortWith(t, mt.name+" with another coin", "other than the collateral", mt.call)
	}
	if got := ReserveOf(CollateralUgnot); got != reserve {
		t.Fatalf("refused payments moved the reserve from %d to %d", reserve, got)
	}
	// The origin check runs last, and the chain reverts the whole message when
	// it fails. revive does not revert, so only the abort is checked here.
	testing.SetRealm(testing.NewUserRealm(bob()))
	for _, mt := range mints {
		testing.SetOriginSend(paid)
		mustAbortWith(t, "nested "+mt.name, "invalid non-origin call", func() {
			callNested(mt.call)
		})
	}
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

// A deployment realm pays a mint with the credit it made in the same call.
// Without a credit its mint aborts, even while the realm holds collateral that
// a market locked, and neither a user nor an unlisted realm can spend the
// credit.
func TestDeploymentRealmSpendsItsCredit(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	m, _ := CreateMarket(cross(cur), "Credited mints", alice(), CollateralUgnot, nowUnix()+3600, false)
	fund(cur, t, 5_000)
	Split(cross(cur), m, 5_000, alice())
	noFunds()

	router := testing.NewCodeRealm(shares.RouterPath).Address()
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	mustAbortWith(t, "uncredited split", "collateral not deposited", func() {
		Split(cross(cur), m, 1_000, router)
	})
	testing.IssueCoins(pammAddr(), chain.NewCoins(chain.NewCoin(CollateralUgnot, 1_000)))
	Credit(cross(cur), math.I64(1_000))
	if free := FreeReserve(CollateralUgnot); free != 1_000 {
		t.Fatalf("free reserve after the credit: %d", free)
	}

	testing.SetRealm(testing.NewCodeRealm("gno.land/r/demo/other"))
	mustAbortWith(t, "split by an unlisted realm", "direct user call or a deployment realm", func() {
		Split(cross(cur), m, 1_000, bob())
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "unpaid split by a user", "exactly the collateral", func() {
		Split(cross(cur), m, 1_000, bob())
	})

	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	Split(cross(cur), m, 1_000, router)
	eqUint(t, "router YES", shares.BalanceOf(router, m), 1_000)
	eqUint(t, "market locked", GetMarket(m).CollateralLocked, 6_000)
	if got := ReserveOf(CollateralUgnot); got != 6_000 {
		t.Fatalf("reserve: %d", got)
	}
	if free := FreeReserve(CollateralUgnot); free != 0 {
		t.Fatalf("free reserve after the split: %d", free)
	}
}

// The five entry points that mint take int64 amounts, which a MsgCall can pass,
// and a negative collateral or minimum aborts.
func TestMintsRejectANegativeAmount(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(bob()))
	noFunds()
	m, _ := CreateMarket(cross(cur), "Negative amounts", bob(), CollateralUgnot, nowUnix()+3600, false)
	mustAbortWith(t, "negative Split", "VALIDATION collateralIn is negative", func() {
		Split(cross(cur), m, -1, bob())
	})
	mustAbortWith(t, "negative BuyYes", "VALIDATION collateralIn is negative", func() {
		BuyYes(cross(cur), m, -1, 0, 0, "30", bob(), 0)
	})
	mustAbortWith(t, "negative minYesOut", "VALIDATION minYesOut is negative", func() {
		BuyYes(cross(cur), m, 1_000, -1, 0, "30", bob(), 0)
	})
	mustAbortWith(t, "negative minSwapOut", "VALIDATION minSwapOut is negative", func() {
		BuyNo(cross(cur), m, 1_000, 0, -1, "30", bob(), 0)
	})
	mustAbortWith(t, "negative minLiquidity", "VALIDATION minLiquidity is negative", func() {
		SplitAndAddLiquidity(cross(cur), m, 1_000, "30", 0, 0, -1, bob(), 0)
	})
	mustAbortWith(t, "negative seed", "VALIDATION collateralIn is negative", func() {
		CreateMarketAndSeed(cross(cur), "Negative seed", bob(), CollateralUgnot, nowUnix()+3600,
			false, -1, "30", 0, bob(), 0)
	})
	if got := ReserveOf(CollateralUgnot); got != 0 {
		t.Fatalf("reserve: %d", got)
	}
}
