package router

import (
	"chain"
	"chain/runtime"
	"fmt"
	"strings"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/r/gauge/pamm"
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

// runRealm is the realm a MsgRun script of the user runs in. OriginSend reports
// the script's coins there, but they never leave the user.
func runRealm(cur realm, user address) {
	testing.SetRealm(runtime.NewRealm(user, "gno.land/e/"+user.String()+"/run"))
}

// fundedMarket bootstraps a market whose budget the router holds, so a call that
// spends collateral without paying would take it.
var fundedMarket = func(cur realm, t *testing.T, desc string, budget int64) string {
	t.Helper()
	market := bootstrapClosable(cur, t, desc, 1_000_000)
	pay(cur, alice(), budget)
	FundBudget(cross(cur), market, budget)
	testing.SetOriginSend(chain.NewCoins())
	return market
}

// Every entry point that spends collateral refuses a user call that sends none,
// and the collateral the router already holds stays put.
func TestPaymentRequiredFromAUserCall(cur realm, t *testing.T) {
	resetRealm()
	market := fundedMarket(cur, t, "Unpaid calls", 500_000)
	before := routerBalance()
	testing.SetRealm(testing.NewUserRealm(dave()))
	testing.SetOriginSend(chain.NewCoins())
	const want = "exactly the collateral"
	c := int64(10_000)
	mustAbortWith(t, "Buy", want, func() {
		Buy(cross(cur), market, true, c, 0, dave())
	})
	mustAbortWith(t, "BuyWithSweep", want, func() {
		BuyWithSweep(cross(cur), market, true, c, 0, 5000, dave(), 0)
	})
	mustAbortWith(t, "FundBudget", want, func() {
		FundBudget(cross(cur), market, c)
	})
	mustAbortWith(t, "MintAndSellOther", want, func() {
		MintAndSellOther(cross(cur), market, c, true, 0, dave(), 0)
	})
	mustAbortWith(t, "MintAndVault", want, func() {
		MintAndVault(cross(cur), market, c, true, dave())
	})
	mustAbortWith(t, "ProvideLiquidity", want, func() {
		ProvideLiquidity(cross(cur), market, c, 0, 0, 0, 0, 0, dave(), 0)
	})
	mustAbortWith(t, "BootstrapMarket", want, func() {
		BootstrapMarket(cross(cur), "Unpaid seed", dave(), nowUnix()+86400, false, "30", c, dave())
	})
	if after := routerBalance(); after != before {
		t.Fatalf("router balance moved from %d to %d", before, after)
	}
	// Sending less, or more, than the collateral is refused as well.
	pay(cur, dave(), 9_999)
	mustAbortWith(t, "Buy paying less", want, func() {
		Buy(cross(cur), market, true, c, 0, dave())
	})
	pay(cur, dave(), 10_001)
	mustAbortWith(t, "Buy paying more", want, func() {
		Buy(cross(cur), market, true, c, 0, dave())
	})
}

// A MsgRun script's coins stay with its caller, so the router refuses them
// even though OriginSend reports them.
func TestPaymentRefusesAMsgRunScript(cur realm, t *testing.T) {
	resetRealm()
	market := fundedMarket(cur, t, "Script call", 500_000)
	before := routerBalance()
	runRealm(cur, dave())
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 10_000)))
	mustAbortWith(t, "Buy from a script", "direct user call", func() {
		Buy(cross(cur), market, true, 10_000, 0, dave())
	})
	if after := routerBalance(); after != before {
		t.Fatalf("router balance moved from %d to %d", before, after)
	}
	// A script's Multicall has no envelope.
	runRealm(cur, dave())
	mustAbortWith(t, "Multicall buy from a script", "exceeds the collateral envelope", func() {
		Multicall(cross(cur), []Op{{Kind: "buy", MarketId: market, BuyYes: true,
			Amount: math.I64(10_000), MinOut: zero()}}, dave())
	})
	testing.SetOriginSend(chain.NewCoins())
}

// The coins of a MsgCall reach only the realm the message names. A paid call
// made from anywhere but the message's entry fails the origin check.
func TestPaymentRequiresTheOriginCall(cur realm, t *testing.T) {
	resetRealm()
	market := fundedMarket(cur, t, "Nested call", 500_000)
	pay(cur, bob(), 10_000)
	mustAbortWith(t, "nested Buy", "invalid non-origin call", func() {
		Buy(cross(cur), market, true, 10_000, 0, bob())
	})
	testing.SetOriginSend(chain.NewCoins())
}

// The review's reproduction: Dave funds market B's budget without paying, and
// the budget of market A would pay Bob at B's settlement.
func TestUnpaidBudgetCannotTakeAnotherMarketsBudget(cur realm, t *testing.T) {
	resetRealm()
	fundedMarket(cur, t, "Market A", 500_000)
	b := bootstrapClosable(cur, t, "Market B", 1_000_000)
	depositSide(cur, bob(), b, true, 10_000)
	if got := routerBalance(); got != 500_000 {
		t.Fatalf("router balance: %d", got)
	}

	testing.SetRealm(testing.NewUserRealm(dave()))
	testing.SetOriginSend(chain.NewCoins())
	mustAbortWith(t, "unpaid FundBudget", "exactly the collateral", func() {
		FundBudget(cross(cur), b, 400_000)
	})
	eqUint(t, "budget of B", BudgetOf(b), 0)

	testing.SetRealm(testing.NewUserRealm(alice()))
	pamm.CloseMarket(cross(cur), b)
	SettleRebalanceBudget(cross(cur), b)
	_, _, pending := PositionOf(b, bob())
	eqUint(t, "Bob's collateral from B", pending, 0)
	if got := routerBalance(); got != 500_000 {
		t.Fatalf("router balance after B settled: %d", got)
	}
}

// The router pays the book as a deployment realm: it moves the user's coins in
// before each call, and the book accepts them without an origin check. The
// BuyWithSweep tests in sweep_test.gno cover the sweep path.
func TestMulticallPaysTheBookAsADeploymentRealm(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Multicall book payment", 1_000_000)
	placeAsk(cur, t, market, alice(), 10, 4000)
	testing.SetOriginSend(chain.NewCoins())
	book := bookBalance()
	pay(cur, bob(), 1_004)
	Multicall(cross(cur), []Op{
		{Kind: "bid", MarketId: market, BuyYes: true, Amount: math.I64(1_000), PriceBps: 3000},
		{Kind: "fillAsk", MarketId: market, BuyYes: true, Amount: math.I64(10), PriceBps: 4000},
	}, bob())
	testing.SetOriginSend(chain.NewCoins())
	if got := bookBalance() - book; got != 1_004 {
		t.Fatalf("the book received %d", got)
	}
	eqUint(t, "Bob's YES shares", shares.BalanceOf(bob(), market), 10)
	if got := routerBalance(); got != 0 {
		t.Fatalf("router retained %d", got)
	}
}

// Multicall refuses a coin other than the collateral, as the single calls do,
// so that coin is not stranded in the router, with or without collateral.
func TestMulticallRefusesAnotherCoin(cur realm, t *testing.T) {
	resetRealm()
	market := bootstrap(cur, t, "Multicall other coin", 1_000_000)
	before := routerBalance()
	testing.SetRealm(testing.NewUserRealm(dave()))
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin("uatom", 5)))
	mustAbortWith(t, "Multicall with only another coin", "other than the collateral", func() {
		Multicall(cross(cur), []Op{}, dave())
	})
	testing.SetOriginSend(chain.NewCoins(chain.NewCoin(Denom, 10_000), chain.NewCoin("uatom", 5)))
	mustAbortWith(t, "Multicall with collateral and another coin", "other than the collateral", func() {
		Multicall(cross(cur), []Op{{Kind: "split", MarketId: market, Amount: math.I64(10_000)}}, dave())
	})
	testing.SetOriginSend(chain.NewCoins())
	if after := routerBalance(); after != before {
		t.Fatalf("router balance moved from %d to %d", before, after)
	}
}

// MsgCall passes amounts as int64, and every paid entry point refuses a
// negative one before it checks the payment.
func TestPaidEntryPointsRejectNegativeAmounts(cur realm, t *testing.T) {
	resetRealm()
	market := fundedMarket(cur, t, "Negative amounts", 500_000)
	before := routerBalance()
	testing.SetRealm(testing.NewUserRealm(dave()))
	testing.SetOriginSend(chain.NewCoins())
	const want = "VALIDATION collateralIn is negative"
	mustAbortWith(t, "Buy", want, func() {
		Buy(cross(cur), market, true, -1, 0, dave())
	})
	mustAbortWith(t, "Buy minimum", "VALIDATION minSharesOut is negative", func() {
		Buy(cross(cur), market, true, 10_000, -1, dave())
	})
	mustAbortWith(t, "BuyWithSweep", want, func() {
		BuyWithSweep(cross(cur), market, true, -10_000, 0, 5000, dave(), 0)
	})
	mustAbortWith(t, "FundBudget", "VALIDATION amount is negative", func() {
		FundBudget(cross(cur), market, -10_000)
	})
	mustAbortWith(t, "MintAndSellOther", want, func() {
		MintAndSellOther(cross(cur), market, -10_000, true, 0, dave(), 0)
	})
	mustAbortWith(t, "MintAndVault", want, func() {
		MintAndVault(cross(cur), market, -10_000, true, dave())
	})
	mustAbortWith(t, "ProvideLiquidity", "VALIDATION collateral is negative", func() {
		ProvideLiquidity(cross(cur), market, -10_000, 0, 0, 0, 0, 0, dave(), 0)
	})
	mustAbortWith(t, "ProvideLiquidity minimum", "VALIDATION minAmount1 is negative", func() {
		ProvideLiquidity(cross(cur), market, 10_000, 0, 0, 0, 0, -1, dave(), 0)
	})
	mustAbortWith(t, "BootstrapMarket", "VALIDATION collateralForLP is negative", func() {
		BootstrapMarket(cross(cur), "Negative seed", dave(), nowUnix()+86400, false, "30", -1, dave())
	})
	if after := routerBalance(); after != before {
		t.Fatalf("router balance moved from %d to %d", before, after)
	}
}
