package resolver

import (
	"chain"
	"chain/banker"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/shares"
)

func resolverAddr() address {
	return chain.PackageAddress("gno.land/r/gauge/resolver")
}

func coinOf(who address) int64 {
	return banker.NewReadonlyBanker().GetCoin(who, Denom)
}

func fundResolver(amount int64) {
	coins := chain.NewCoins(chain.NewCoin(Denom, amount))
	testing.IssueCoins(resolverAddr(), coins)
	testing.SetOriginSend(coins)
}

func eqUint(t *testing.T, label string, got *uint256.Uint, want int64) {
	t.Helper()
	if got.String() != math.I64(want).String() {
		t.Fatalf("%s: got %s, want %d", label, got.String(), want)
	}
}

// TestBuildDescription covers the description helper.
func TestBuildDescription(cur realm, t *testing.T) {
	if got := BuildDescription("ETH price", Scalar, GTE, math.I64(3000), uint256.Zero()); got !=
		"ETH price is at or above 3000" {
		t.Fatalf("scalar description: %s", got)
	}
	if got := BuildDescription("TVL", Range, GTE, math.I64(100), math.I64(200)); got !=
		"TVL stays between 100 and 200" {
		t.Fatalf("range description: %s", got)
	}
	if got := BuildDescription("ratio", Ratio, LT, math.I64(5), uint256.Zero()); got !=
		"ratio ratio is below 5" {
		t.Fatalf("ratio description: %s", got)
	}
	if OpName(NEQ) != "not equal to" {
		t.Fatalf("op name: %s", OpName(NEQ))
	}
}

// TestCreateAndSeed covers the constructors that seed a pool in the same call.
func TestCreateAndSeed(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(50_000)
	marketId, liquidity := CreateNumericMarketAndSeed(cross(cur), "Seeded numeric", GTE,
		"10", nowUnix()+7200, 0, true, 50_000, "30")
	if liquidity.IsZero() {
		t.Fatal("no liquidity minted")
	}
	if ammSupply(marketId).IsZero() {
		t.Fatal("the pool has no supply")
	}
	if bps := spotBps(marketId); bps != 5000 {
		t.Fatalf("spot: %d", bps)
	}

	fundResolver(10_000)
	ratioId, liquidity := CreateRatioMarketAndSeed(cross(cur), "Seeded ratio", GT, "2",
		nowUnix()+7200, 0, true, 10_000, "30")
	if liquidity.IsZero() || ratioId == "" {
		t.Fatal("ratio seeding failed")
	}
	checkFreeReserve(t, "seed")
}

// checkFreeReserve fails unless the market realm owes all of its reserve, which
// holds when every constructor spends exactly what it credited in the same
// call.
func checkFreeReserve(t *testing.T, step string) {
	t.Helper()
	if free := pamm.FreeReserve(Denom); free != 0 {
		t.Fatalf("%s: the market realm holds %d of free reserve", step, free)
	}
}

// TestCreateSeedAndBuy covers the constructor that seeds and buys.
func TestCreateSeedAndBuy(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	fundResolver(51_000)
	marketId, bought := CreateNumericMarketSeedAndBuy(cross(cur), "Seed and buy", GTE,
		"10", nowUnix()+7200, 0, true, 50_000, true, 1_000, "30")
	if bought.IsZero() {
		t.Fatal("no shares bought")
	}
	if !sharesBalance(marketId, alice()).Eq(bought) {
		t.Fatal("the buyer did not receive the shares")
	}

	fundResolver(10_500)
	ratioId, bought := CreateRatioMarketSeedAndBuy(cross(cur), "Seed and buy ratio", GT,
		"2", nowUnix()+7200, 0, true, 10_000, false, 500, "30")
	if bought.IsZero() || ratioId == "" {
		t.Fatal("ratio seed and buy failed")
	}
	checkFreeReserve(t, "seed and buy")
}

// TestRegisterConditionForExistingMarket covers attaching a condition to a market
// that another realm created.
func TestRegisterConditionForExistingMarket(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	otherResolver, _ := pamm.CreateMarket(cross(cur), "Other resolver", alice(), Denom,
		nowUnix()+7200, true)
	mustAbort(t, "incompatible resolver", func() {
		RegisterConditionForExistingMarket(cross(cur), otherResolver, Scalar, GTE, math.I64(42),
			uint256.Zero(), 60)
	})
	marketId, _ := pamm.CreateMarket(cross(cur), "Foreign market", resolverAddr(), Denom,
		nowUnix()+7200, true)

	testing.SetRealm(testing.NewUserRealm(bob()))
	RegisterConditionForExistingMarket(cross(cur), marketId, Scalar, GTE, math.I64(42),
		uint256.Zero(), 60)
	m := GetMarket(marketId)
	if m.Op != GTE || m.Threshold.String() != "42" {
		t.Fatal("the condition was not stored")
	}
	mustAbort(t, "double registration", func() {
		RegisterConditionForExistingMarket(cross(cur), marketId, Scalar, GTE, math.I64(42),
			uint256.Zero(), 60)
	})

	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), bob(), pubKeyForTest())
	testing.SetRealm(testing.NewUserRealm(bob()))
	SubmitReport(cross(cur), marketId, math.I64(42), uint256.Zero(), "")
	testing.SkipHeights(21)
	if !Finalize(cross(cur), marketId) || !pamm.MarketInfo(marketId).Resolved {
		t.Fatal("a registered condition must actually be able to settle its market")
	}

	// The ratio variant is a thin wrapper over the same path.
	otherId, _ := pamm.CreateMarket(cross(cur), "Foreign ratio market", resolverAddr(), Denom,
		nowUnix()+7200, true)
	RegisterRatioConditionForExistingMarket(cross(cur), otherId, LTE, math.I64(3), 0)
	if GetMarket(otherId).Kind != Ratio {
		t.Fatal("the ratio condition was not stored")
	}
}

// TestPreview covers the preview of a settlement.
func TestPreview(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateNumericMarket(cross(cur), "Preview market", GTE, math.I64(100),
		nowUnix()+3600, 0, true)

	hasReport, wouldWin, value, ready := Preview(marketId)
	if hasReport || wouldWin || ready {
		t.Fatal("a market without a report is not ready")
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), pubKeyForTest())
	SubmitReport(cross(cur), marketId, math.I64(150), uint256.Zero(), "")
	hasReport, wouldWin, value, ready = Preview(marketId)
	if !hasReport || !wouldWin {
		t.Fatalf("preview: report %v win %v", hasReport, wouldWin)
	}
	eqUint(t, "preview value", value, 150)
	if !ready || !Finalize(cross(cur), marketId) {
		t.Fatal("an eligible early YES should preview and settle")
	}
	_, _, _, ready = Preview(marketId)
	if ready {
		t.Fatal("a finalized report cannot settle again")
	}
}

// pubKeyForTest returns a well formed ed25519 public key in hex.
func pubKeyForTest() string {
	key := ""
	for i := 0; i < 64; i++ {
		key = key + "0"
	}
	return key
}

// TestResolveExpiredFalse covers the path that settles a market which ended
// without a report.
func TestResolveExpiredFalse(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	// A market whose resolver may close it early.
	marketId, _ := CreateNumericMarket(cross(cur), "Expired market", GTE, math.I64(100),
		nowUnix()+7200, 0, true)

	mustAbort(t, "resolve before the close", func() {
		ResolveExpiredFalse(cross(cur), marketId)
	})

	// Once the market is closed, it settles to false without a report.
	testing.SetRealm(testing.NewCodeRealm("gno.land/r/gauge/resolver"))
	pamm.CloseMarket(cross(cur), marketId)
	if ResolveExpiredFalse(cross(cur), marketId) {
		t.Fatal("an expired market resolved to true")
	}
	if !IsResolved(marketId) {
		t.Fatal("the market is not resolved")
	}
	if OutcomeOf(marketId) {
		t.Fatal("the outcome is not false")
	}
	mustAbort(t, "second settlement", func() {
		ResolveExpiredFalse(cross(cur), marketId)
	})
}

// ammSupply returns the LP supply of the pool of a market.
func ammSupply(marketId string) *uint256.Uint {
	_, _, _, poolId := amm.PoolKey(poolIdsOf(marketId))
	return amm.LpSupply(poolId)
}

func spotBps(marketId string) int64 {
	_, _, _, poolId := amm.PoolKey(poolIdsOf(marketId))
	return amm.SpotPriceBps(poolId)
}

func poolIdsOf(marketId string) (string, string, string) {
	m := pamm.MarketInfo(marketId)
	return m.Id, m.NoId, "30"
}

func sharesBalance(marketId string, who address) *uint256.Uint {
	return shares.BalanceOf(who, marketId)
}
