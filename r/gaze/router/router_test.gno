package router

import (
	"chain"
	"chain/banker"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func resetRealm() {
	vaults = avl.NewTree()
	checkpoints = avl.NewTree()
	positions = avl.NewTree()
	feeIds = avl.NewTree()
	markets = avl.NewTree()
}

func routerAddr() address {
	return testing.NewCodeRealm("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router").Address()
}

func pammRealmAddr() address {
	return chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm")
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

// ageDeposit back-dates the last deposit of a vault position by the cooldown
// that deposit started, so that the cooldown has elapsed. Gno tests cannot move
// the clock back, so the timestamp is the only thing to move.
func ageDeposit(marketId string, user address) {
	p := getPositionIfAny(marketId, user)
	if p != nil {
		p.LastDeposit = nowUnix() - p.Cooldown
	}
}

// fillPrice returns the price in basis points at which the vault sells one side
// of a market now (vaultOffer). It panics when the side offers nothing: the
// pool's window is not ready or does not cover the side's shares for sale.
func fillPrice(market string, isYes bool) int64 {
	price, offered := vaultOffer(market, isYes)
	if offered.IsZero() {
		panic("the vault offers nothing on this side")
	}
	return price
}

// vaultHasDeposits reports whether either side of a market's vault has a
// deposit.
func vaultHasDeposits(market string) bool {
	v := getVault(market)
	return v.yes.deposits > 0 || v.no.deposits > 0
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

// pricedSeed is the pool seed of pricedMarket. A vault side sells only while
// the least reserve of its pool over the last 1,800 seconds covers all the
// shares the side has for sale (VAULT-SPEC D7), so the vault of such a market
// sells sides of up to pricedSeed + 1 shares. The pool refuses a buy of more
// than about a quarter of its seed under its price impact ceiling, so such a
// buy that the vault does not fill reaches the mint path.
const pricedSeed int64 = 200_000

// deepSeed is the pool seed of markets whose vault sides hold millions of
// shares.
const deepSeed int64 = 10_000_000

// warmUp advances the chain by MinTwapInterval seconds, the 1,800 seconds of
// the pool's window (amm.VaultWindow), so that the pool of a market seeded at
// bootstrap has a ready window and the checkpoint of the bootstrap opens the
// first window of TwapPriceBps. Like every SkipHeights, it clears the realm and
// the coins the test set.
func warmUp() {
	testing.SkipHeights(MinTwapInterval / 5)
}

// pooledMarket bootstraps a market whose pool is seeded with seed and warms it
// up. Its pool stays at even odds, so the vault sells either side at 5000 plus
// half the spread, 5050, while the side has at most seed shares for sale.
var pooledMarket = func(cur realm, t *testing.T, desc string, seed int64) string {
	t.Helper()
	market := bootstrap(cur, t, desc, seed)
	warmUp()
	return market
}

// pricedMarket is pooledMarket with pricedSeed.
var pricedMarket = func(cur realm, t *testing.T, desc string) string {
	t.Helper()
	return pooledMarket(cur, t, desc, pricedSeed)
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

	minted := DepositToVault(cross(cur), marketId, true, math.ToInt64(bought), bob())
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
	WithdrawFromVault(cross(cur), marketId, true, math.ToInt64(minted), bob())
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
	DepositToVault(cross(cur), marketId, true, math.ToInt64(bought), bob())

	// The vault sells once the pool has a full window.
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
	out, source := Sell(cross(cur), marketId, true, math.ToInt64(bought), 0, bob())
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

// QuoteSell and Sell agree on unchanged inputs: a sale in the block of its
// quote, on the same pool state, pays exactly the quoted collateral.
func TestQuoteSellMatchesExecution(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Quote sell", 2_000_000)
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(200_000)
	bought, _ := Buy(cross(cur), marketId, true, 200_000, 0, bob())
	quote := QuoteSell(marketId, true, bought)
	if quote.IsZero() {
		t.Fatal("quote is zero")
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	out, _ := Sell(cross(cur), marketId, true, math.ToInt64(bought), 0, bob())
	if !out.Eq(quote) {
		t.Fatalf("quote %s, execution %s", quote.String(), out.String())
	}
}

// A pool without liquidity has no window and no accumulator, so a market seeded
// with nothing never offers vault shares however long it waits, and its TWAP
// view reads 0 (VAULT-SPEC D7). A sale has no route there: it aborts before it
// takes a share, and neither the vault's inventory nor the budget pays for it
// (VAULT-SPEC D2).
func TestMarketWithoutPoolLiquidityHasNoVaultOfferOrSaleRoute(cur realm, t *testing.T) {
	resetRealm()
	marketId := bootstrap(cur, t, "Market without pool liquidity", 0)
	m := pamm.GetMarket(marketId)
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
	// The mint left Bob 100,000 NO in the vault, which the vault does not offer.
	if quote := QuoteBootstrapBuy(marketId, false, math.I64(10_000)); !quote.VaultShares.IsZero() {
		t.Fatal("the vault quoted a fill without a price window")
	}
	if b := GetLiquidityBreakdown(marketId, false); !b.VaultDepth.IsZero() || b.EffectiveBps != 0 {
		t.Fatalf("the breakdown reports %s NO at %d", b.VaultDepth.String(), b.EffectiveBps)
	}
	if quote := QuoteSell(marketId, true, math.I64(1_000)); !quote.IsZero() {
		t.Fatalf("a sale without a route quoted %s", quote.String())
	}
	held := shares.BalanceOf(bob(), m.Id)
	yesD, noD, _ := VaultState(marketId)
	coins := routerBalance()
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "sale without a route", "no route", func() {
		Sell(cross(cur), marketId, true, 1_000, 0, bob())
	})
	if !shares.BalanceOf(bob(), m.Id).Eq(held) {
		t.Fatal("the refused sale took the seller's shares")
	}
	if y, n, _ := VaultState(marketId); !y.Eq(yesD) || !n.Eq(noD) || routerBalance() != coins {
		t.Fatal("the refused sale changed the vault or the router's collateral")
	}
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

// TestBuyFollowsTheCeilingThePoolEnforces compares a buy of 400,000 on two
// pools of pricedSeed per side, with the same token order, whose policies keep
// the 1,200 bps price impact limit and differ only in the price impact flag.
// Where the pool enforces the ceiling, the buy is too large for the AMM and
// takes the mint path. Where the flag is off, the pool accepts the swap and the
// AMM takes the buy. On both, QuoteBootstrapBuy names the venue Buy takes and
// the shares it delivers, QuoteBuy agrees on the vault and AMM part, and the
// buy passes a minimum equal to the quote. On a third pool without the flag, a
// minimum one share above the quote aborts.
func TestBuyFollowsTheCeilingThePoolEnforces(cur realm, t *testing.T) {
	resetRealm()
	const amount = 400_000
	open := func(prefix string, enforced bool) string {
		market := saleMarket(cur, t, prefix, true, pricedSeed, 0)
		if !enforced {
			poolId, _ := poolFor(market)
			cfg := pamm.GetMarketFeeConfig(market)
			cfg.Flags = cfg.Flags &^ feehook.FlagPriceImpact
			testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
			amm.SetPolicy(cross(cur), poolId, cfg)
		}
		return market
	}
	for _, c := range []struct {
		market string
		source string
	}{{open("Buy ceiling enforced", true), "mint"}, {open("Buy ceiling flag off", false), "amm"}} {
		poolId, yesIsId0 := poolFor(c.market)
		if amm.MaxPriceImpactBps(poolId) != 1200 ||
			amm.PriceImpactOf(poolId, math.I64(amount), !yesIsId0, nowUnix()) <= 1200 {
			t.Fatalf("%s: the buy does not test the configured limit", c.source)
		}
		quote := QuoteBootstrapBuy(c.market, true, math.I64(amount))
		quoted, fromVault := QuoteBuy(c.market, true, math.I64(amount))
		if quote.Source != c.source || !quoted.Eq(math.Add(quote.VaultShares, quote.AmmShares)) ||
			!fromVault.Eq(quote.VaultShares) {
			t.Fatalf("%s: quoted %s from %s, %s from the vault and the AMM", c.source,
				quote.Shares.String(), quote.Source, quoted.String())
		}
		before := shares.BalanceOf(bob(), c.market)
		testing.SetRealm(testing.NewUserRealm(bob()))
		fundRouter(amount)
		out, source := Buy(cross(cur), c.market, true, amount, math.ToInt64(quote.Shares), bob())
		if source != c.source || !out.Eq(quote.Shares) ||
			!math.Sub(shares.BalanceOf(bob(), c.market), before).Eq(out) {
			t.Fatalf("%s: bought %s from %s, quoted %s", c.source, out.String(), source,
				quote.Shares.String())
		}
	}

	third := open("Buy ceiling minimum", false)
	quote := QuoteBootstrapBuy(third, true, math.I64(amount))
	if quote.Source != "amm" {
		t.Fatalf("the third pool quoted the buy from %s", quote.Source)
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	fundRouter(amount)
	mustAbortWith(t, "a minimum above the quote", "insufficient output", func() {
		Buy(cross(cur), third, true, amount, math.ToInt64(quote.Shares)+1, bob())
	})
}
