package router

import (
	"chain"
	"chain/banker"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

func resetRealm() {
	vaults = avl.NewTree()
	checkpoints = avl.NewTree()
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
	return testutils.TestAddress("alice")
}

func bob() address {
	return testutils.TestAddress("bob")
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

// fillPrice returns the price a vault fill of one side pays now. It panics when
// the market has no price window.
func fillPrice(market string, isYes bool) int64 {
	p, ok := openPrice(market)
	if !ok {
		panic("the market has no price window")
	}
	return buyPrice(salePrice(isYes, p, blockOpenBps(market)))
}

func mustAbort(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
}

// checkFreeReserve fails unless the market realm owes all of its reserve, which
// holds when every mint spends exactly what the router credited for it in the
// same call.
func checkFreeReserve(t *testing.T, step string) {
	t.Helper()
	if free := pamm.FreeReserve(Denom); free != 0 {
		t.Fatalf("%s: the market realm holds %d of free reserve", step, free)
	}
}

var bootstrap = func(cur realm, t *testing.T, desc string, seed int64) string {
	t.Helper()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(seed)
	// A close a day out keeps the bootstrap mint window open, which the source
	// router closes four hours before the close time.
	marketId, _ := BootstrapMarket(cross(cur), desc, alice(), nowUnix()+86400, false, "30", seed, alice())
	if !IsBootstrapped(marketId) {
		t.Fatal("market not bootstrapped")
	}
	return marketId
}

// pricedSeed is the smallest pool seed the AMM accepts. The vault prices a
// market only from its pool's accumulator (VAULT-SPEC D7), and a pool this
// small takes no buy of more than a few hundred units within its price impact
// ceiling. Tests that need the vault to sell at even odds while vault fills and
// the mint path serve the buys, which used to run on a market without a pool,
// run on such a market.
const pricedSeed int64 = 1_001

// warmUp advances the chain by MinTwapInterval seconds, so that the checkpoint
// a market recorded at bootstrap opens its first price window. Calls in the
// same block then price the vault over that window. Like every SkipHeights, it
// clears the realm and the coins the test set.
func warmUp() {
	testing.SkipHeights(MinTwapInterval / 5)
}

// pricedMarket bootstraps a market with pricedSeed and warms it up. Its pool
// stays at even odds, so the vault sells at 5000 plus the spread.
var pricedMarket = func(cur realm, t *testing.T, desc string) string {
	t.Helper()
	market := bootstrap(cur, t, desc, pricedSeed)
	warmUp()
	return market
}

func TestBootstrapSeedsPool(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Bootstrap pool", 1_000_000)
	checkFreeReserve(t, "seeded bootstrap")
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
	out, source := Buy(cross(cur), marketId, true, 100_000, 0, bob())
	checkFreeReserve(t, "mint fallback")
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
	bought, _ := Buy(cross(cur), marketId, true, 200_000, 0, bob())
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
	bought, _ := Buy(cross(cur), marketId, true, 200_000, 0, bob())
	testing.SetRealm(testing.NewUserRealm(bob()))
	DepositToVault(cross(cur), marketId, true, bought, bob())

	// The vault sells once the market has a price.
	warmUp()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundRouter(100_000)
	out, source := Buy(cross(cur), marketId, true, 100_000, 0, alice())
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
	bought, source := Buy(cross(cur), marketId, true, 300_000, 0, bob())
	if source != "amm" {
		t.Fatalf("buy source: %s", source)
	}
	checkFreeReserve(t, "buy through the AMM")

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
	bought, _ := Buy(cross(cur), marketId, true, 200_000, 0, bob())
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

// A pool without liquidity has no accumulator, so a market seeded with nothing
// has no price however long it waits (VAULT-SPEC D7). A sale that would merge
// against the vault is refused even with a budget, and the vault sells nothing.
func TestMarketWithoutPoolLiquidityHasNoPrice(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Market without pool liquidity", 0)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(100_000)
	if _, source := Buy(cross(cur), marketId, true, 100_000, 0, bob()); source != "mint" {
		t.Fatalf("source: %s", source)
	}
	pay(cur, alice(), 100_000)
	FundBudget(cross(cur), marketId, 100_000)
	testing.SetOriginSend(chain.NewCoins())
	for i := 0; i < 3; i++ {
		warmUp()
		UpdateTwap(cross(cur), marketId)
	}
	if p := TwapPriceBps(marketId); p != 0 {
		t.Fatalf("a market without pool liquidity has price %d", p)
	}
	if quote := QuoteBootstrapBuy(marketId, false, math.I64(10_000)); !quote.VaultShares.IsZero() {
		t.Fatal("the vault quoted a fill without a price")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "sale against the vault", "no price", func() {
		Sell(cross(cur), marketId, true, math.I64(1_000), uint256.Zero(), bob())
	})
	eqUint(t, "budget", BudgetOf(marketId), 100_000)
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
	out, source := Buy(cross(cur), marketId, true, 400_000, 0, bob())
	if out.IsZero() {
		t.Fatal("no shares delivered")
	}
	if source == "amm" {
		t.Fatal("an oversized order was routed to the AMM")
	}
}
