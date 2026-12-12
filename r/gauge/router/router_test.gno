package router

import (
	"chain"
	"chain/banker"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

func resetRealm() {
	vaults = avl.NewTree()
	observations = avl.NewTree()
	positions = avl.NewTree()
	feeIds = avl.NewTree()
	markets = avl.NewTree()
}

func routerAddr() address {
	return testing.NewCodeRealm("gno.land/r/gauge/router").Address()
}

func pammRealmAddr() address {
	return chain.PackageAddress("gno.land/r/gauge/pamm")
}

func alice() address {
	return address("g1alice0000000000000000000000000000000000")
}

func bob() address {
	return address("g1bob000000000000000000000000000000000000")
}

func fundRouter(amount int64) {
	coins := chain.NewCoins(chain.NewCoin("ugnot", amount))
	testing.IssueCoins(routerAddr(), coins)
	testing.SetOriginSend(coins)
}

// pay sets up a MsgCall from a user that sends amount collateral: the user
// calls directly, OriginSend carries the coins, and the router holds them, as
// the chain credits them before execution. SetRealm acts through cur, so the
// helper takes it.
//
// runtime.AssertOriginCall counts named call frames, so a paying entry point
// must be called straight from the test function. Test helpers that make such a
// call are function values: a closure of this realm adds no frame.
func pay(cur realm, user address, amount int64) {
	testing.SetRealm(testing.NewUserRealm(user))
	fundRouter(amount)
}

func routerBalance() int64 {
	return banker.NewReadonlyBanker().GetCoin(routerAddr(), "ugnot")
}

// ageDeposit back-dates the last deposit of a vault position so that the
// withdrawal cooldown of the source router has elapsed. Gno tests cannot move the
// clock, so the timestamp is the only thing to move.
func ageDeposit(marketId string, user address) {
	p := getPositionIfAny(marketId, user)
	if p != nil {
		p.LastDeposit = nowUnix() - LateWithdrawCooldown - 1
	}
}

func mustAbort(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
}

var bootstrap = func(cur realm, t *testing.T, desc string, seed int64) string {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(seed)
	// A close a day out keeps the bootstrap mint window open, which the source
	// router closes four hours before the close time.
	marketId, _ := BootstrapMarket(cross(cur), desc, alice(), nowUnix()+86400, false, "30", math.I64(seed), alice())
	if !IsBootstrapped(marketId) {
		t.Fatal("market not bootstrapped")
	}
	return marketId
}

func TestBootstrapSeedsPool(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Bootstrap pool", 1_000_000)
	poolId, _ := poolFor(marketId)
	if amm.LpSupply(poolId).IsZero() {
		t.Fatal("pool has no supply")
	}
	yes, no, budget := VaultState(marketId)
	if !yes.IsZero() || !no.IsZero() || !budget.IsZero() {
		t.Fatal("vault should start empty")
	}
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken at bootstrap")
	}
}

func TestBuyMintsWhenVaultAndPoolEmpty(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Mint fallback", 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	out, source := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	if out.String() != "100000" {
		t.Fatalf("mint fallback output: %s", out.String())
	}
	if source != "mint" {
		t.Fatalf("source: %s", source)
	}
	if !shares.BalanceOf(bob(), marketId).Eq(out) {
		t.Fatal("buyer did not receive the shares")
	}
	_, no, _ := VaultState(marketId)
	if no.String() != "100000" {
		t.Fatalf("opposite side should be vaulted: %s", no.String())
	}
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken after mint")
	}
}

func TestVaultDepositAndWithdraw(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Vault round trip", 1_000_000)
	// Alice holds liquidity; buy a position with bob and deposit it.
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(200_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(200_000), uint256.Zero(), bob())
	if bought.IsZero() {
		t.Fatal("no shares bought")
	}

	minted := DepositToVault(cross(cur), marketId, true, bought, bob())
	if !minted.Eq(bought) {
		t.Fatalf("vault shares: %s", minted.String())
	}
	yes, _, _ := VaultState(marketId)
	if !yes.Eq(bought) {
		t.Fatalf("vault yes: %s", yes.String())
	}
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken after deposit")
	}

	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	before := shares.BalanceOf(bob(), marketId)
	WithdrawFromVault(cross(cur), marketId, true, minted, bob())
	after := shares.BalanceOf(bob(), marketId)
	if after.Lte(before) {
		t.Fatal("shares not returned")
	}
	if !invariantOk(marketId) {
		t.Fatal("vault invariant broken after withdraw")
	}
}

func TestBuyFillsFromVaultFirst(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Vault first", 2_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(200_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(200_000), uint256.Zero(), bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, bought, bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100_000)
	out, source := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), alice())
	if source != "otc" && source != "mult" {
		t.Fatalf("expected a vault fill, got %s", source)
	}
	if out.IsZero() {
		t.Fatal("no shares from vault")
	}
	// The vault paid out shares and accrued collateral to its LPs.
	yes, _, _ := VaultState(marketId)
	if yes.Gte(bought) {
		t.Fatal("vault inventory did not decrease")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	ageDeposit(marketId, bob())
	claimed := ClaimProceeds(cross(cur), marketId, bob())
	if claimed.IsZero() {
		t.Fatal("LP earned nothing from the vault sale")
	}
}

func TestSellUsesAmmAndMerge(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Sell merge", 2_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(300_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(300_000), uint256.Zero(), bob())

	before := shares.BalanceOf(bob(), marketId)
	out, source := Sell(cross(cur), marketId, true, bought, uint256.Zero(), bob())
	if out.IsZero() {
		t.Fatal("no collateral from sale")
	}
	if source != "amm" {
		t.Fatalf("source: %s", source)
	}
	after := shares.BalanceOf(bob(), marketId)
	if after.Gte(before) {
		t.Fatal("position not moved")
	}
	if out.Gt(bought) {
		t.Fatalf("sale returned more than the shares sold: %s", out.String())
	}
}

func TestQuoteSellMatchesExecutionInterval(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote sell", 2_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(200_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(200_000), uint256.Zero(), bob())
	quote := QuoteSell(marketId, true, bought)
	if quote.IsZero() {
		t.Fatal("quote is zero")
	}
	t.Log("bought:", bought.String(), "balance:", shares.BalanceOf(bob(), marketId).String(), "quote:", quote.String())
	testing.SetRealm(testing.NewUserRealm(bob()))
	out, _ := Sell(cross(cur), marketId, true, bought, uint256.Zero(), bob())
	// The quote is computed before the sale moves the pool, so it must be close.
	diff := math.AbsDiff(out, quote)
	tolerance := math.Div(quote, math.I64(10))
	if diff.Gt(tolerance) {
		t.Fatalf("quote %s drifted from execution %s", quote.String(), out.String())
	}
}

func TestTwapStaysAtSpotInsideInterval(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Twap interval", 1_000_000)
	spot := amm.SpotPriceBps(mustPool(marketId))
	if spot != 5000 {
		t.Fatalf("spot: %d", spot)
	}
	twap := TwapPriceBps(marketId)
	if twap < 4900 || twap > 5100 {
		t.Fatalf("twap: %d", twap)
	}
	first := UpdateTwap(cross(cur), marketId)
	testing.SkipHeights(10)
	second := UpdateTwap(cross(cur), marketId)
	if second != first {
		t.Fatal("twap updated inside the minimum interval")
	}
	testing.SkipHeights(400)
	UpdateTwap(cross(cur), marketId)
	UpdateTwap(cross(cur), marketId)
	twap = TwapPriceBps(marketId)
	if twap < 1 || twap > 9999 {
		t.Fatalf("twap out of range: %d", twap)
	}
}

func mustPool(marketId string) string {
	poolId, _ := poolFor(marketId)
	return poolId
}

// revive observes an abort but does not roll back the mutations made before it,
// so the abort test and the success test use separate markets.
func TestBudgetRequiredForScarceSideMerge(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Budget abort market", 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())
	// With no pool the sell path needs the rebalance budget.
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "sell without budget", func() {
		Sell(cross(cur), marketId, true, bought, uint256.Zero(), bob())
	})
}

func TestMergeByMintWithBudget(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Budget merge market", 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	bought, _ := Buy(cross(cur), marketId, true, math.I64(100_000), uint256.Zero(), bob())

	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100_000)
	FundBudget(cross(cur), marketId, math.I64(100_000))
	testing.SetRealm(testing.NewUserRealm(bob()))
	// The NO side keeps its last share, so the merge can take all but one.
	out, source := Sell(cross(cur), marketId, true, math.Sub(bought, uint256.One()), uint256.Zero(), bob())
	if out.IsZero() || source != "mint" {
		t.Fatalf("expected mint merge, got %s %s", source, out.String())
	}
	eqUint(t, "budget after purchasing NO", BudgetOf(marketId), 49_501)
	eqUint(t, "NO provider proceeds", GetUserFullPosition(marketId, bob()).Claimable, 50_499)
}

func TestPammViewOfRouterMarket(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "View market", 500_000)
	info := pamm.MarketInfo(marketId)
	if info.Description != "View market" {
		t.Fatalf("description: %s", info.Description)
	}
	if info.CollateralLocked.String() != "500000" {
		t.Fatalf("locked: %s", info.CollateralLocked.String())
	}
}

func TestMulticallBatchesAndRefunds(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Multicall market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(400_000)
	before := routerBalance()
	ops := []Op{
		{Kind: "buy", MarketId: marketId, BuyYes: true, Amount: math.I64(100_000), MinOut: uint256.Zero()},
		{Kind: "buy", MarketId: marketId, BuyYes: true, Amount: math.I64(100_000), MinOut: uint256.Zero()},
		{Kind: "buy", MarketId: marketId, BuyYes: false, Amount: math.I64(100_000), MinOut: uint256.Zero()},
	}
	sharesOut, _ := Multicall(cross(cur), ops, bob())
	if sharesOut.IsZero() {
		t.Fatal("no shares from the batch")
	}
	// 300k of the 400k envelope was used and 100k was refunded to the caller, so
	// the router must hold nothing beyond the envelope it started with.
	after := routerBalance()
	if before-after != 400_000 {
		t.Fatalf("router outflow %d", before-after)
	}
	if after != 0 {
		t.Fatalf("router retained %d", after)
	}
	refunded := banker.NewReadonlyBanker().GetCoin(bob(), "ugnot")
	if refunded != 100_000 {
		t.Fatalf("refund: %d", refunded)
	}
}

func TestMulticallRejectsOversizedEnvelope(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Multicall guard market", 1_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(50_000)
	mustAbort(t, "envelope exceeded", func() {
		Multicall(cross(cur), []Op{
			{Kind: "buy", MarketId: marketId, BuyYes: true, Amount: math.I64(100_000), MinOut: uint256.Zero()},
		}, bob())
	})
}

func TestMulticallUnknownOp(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(10_000)
	mustAbort(t, "unknown operation", func() {
		Multicall(cross(cur), []Op{{Kind: "teleport", Amount: math.I64(1)}}, bob())
	})
}

func TestBuyRespectsPriceImpactLimit(cur realm, t *testing.T) {
	resetRealm()
	// A thin pool makes a large order exceed the 1200 bps impact ceiling of the
	// default policy, so the order must take the mint path instead of the AMM.
	marketId := bootstrap(cur, t, "Impact limit market", 200_000)
	poolId, _ := poolFor(marketId)
	limit := amm.MaxPriceImpactBps(poolId)
	if limit == 0 {
		t.Fatal("bootstrap should register a price impact limit")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(400_000)
	impact := amm.PriceImpactOf(poolId, math.I64(400_000), true, nowUnix())
	if impact <= limit {
		t.Fatalf("test needs an oversized order: impact %d limit %d", impact, limit)
	}
	out, source := Buy(cross(cur), marketId, true, math.I64(400_000), uint256.Zero(), bob())
	if out.IsZero() {
		t.Fatal("no shares delivered")
	}
	if source == "amm" {
		t.Fatal("an oversized order was routed to the AMM")
	}
}
