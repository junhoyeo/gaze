package amm

import (
	"testing"

	"gno.land/p/gauge/feehook"
	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

func resetRealm() {
	pools = avl.NewTree()
}

func alice() address {
	return address("g1alice0000000000000000000000000000000000")
}

func bob() address {
	return address("g1bob000000000000000000000000000000000000")
}

func ammAddr() address {
	return testing.NewCodeRealm("gno.land/r/gauge/amm").Address()
}

func mustAbort(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
}

// seedShares mints two token ids to a holder through the share realm.
func seedShares(cur realm, to address, id0, id1 string, amount int64) {
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	shares.Mint(cross(cur), to, id0, math.I64(amount))
	shares.Mint(cross(cur), to, id1, math.I64(amount))
}

func TestPoolRegistryAndLiquidity(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("yes-id", "no-id", "30")
	seedShares(cur, alice(), id0, id1, 1_000_000)

	testing.SetRealm(testing.NewUserRealm(alice()))
	used0, used1, liquidity := AddLiquidity(cross(cur), alice(), id0, id1, "30",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice())
	if used0.String() != "500000" || used1.String() != "500000" {
		t.Fatalf("used: %s %s", used0.String(), used1.String())
	}
	if liquidity.IsZero() {
		t.Fatal("no liquidity minted")
	}
	if PoolCount() != 1 {
		t.Fatalf("pool count: %d", PoolCount())
	}
	if !shares.BalanceOf(ammAddr(), id0).Eq(math.I64(500_000)) {
		t.Fatalf("pool inventory: %s", shares.BalanceOf(ammAddr(), id0).String())
	}
	if !shares.BalanceOf(alice(), LpId(poolId)).Eq(liquidity) {
		t.Fatal("lp tokens not minted to the provider")
	}
	if SpotPriceBps(poolId) != 5000 {
		t.Fatalf("balanced price: %d", SpotPriceBps(poolId))
	}
}

func TestSwapMovesInventory(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("swap-yes", "swap-no", "30")
	seedShares(cur, alice(), id0, id1, 2_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "30",
		math.I64(1_000_000), math.I64(1_000_000), uint256.Zero(), uint256.Zero(), alice())

	out := QuoteExactIn(poolId, math.I64(10_000), true, nowUnix())
	if out.IsZero() {
		t.Fatal("quote is zero")
	}
	got := SwapExactIn(cross(cur), alice(), poolId, math.I64(10_000), uint256.Zero(), true, alice())
	if !got.Eq(out) {
		t.Fatalf("execution %s differs from quote %s", got.String(), out.String())
	}
	// Alice kept the inventory she did not deposit and received the swap output.
	if shares.BalanceOf(alice(), id1).String() != "1009900" {
		t.Fatalf("alice id1: %s", shares.BalanceOf(alice(), id1).String())
	}
	r0, r1 := Reserves(poolId)
	if !r0.Eq(math.I64(1_010_000)) {
		t.Fatalf("reserve0: %s", r0.String())
	}
	if r1.Gte(math.I64(1_000_000)) {
		t.Fatalf("reserve1: %s", r1.String())
	}
}

func TestPayerAuthorization(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("auth-yes", "auth-no", "30")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "30",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice())

	// A user may not act for another holder.
	testing.SetRealm(testing.NewUserRealm(address("g1mallory0000000000000000000000000000000")))
	mustAbort(t, "act for another account", func() {
		SwapExactIn(cross(cur), alice(), poolId, math.I64(100), uint256.Zero(), true, alice())
	})
}

func TestRemoveLiquidityReturnsShares(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("rem-yes", "rem-no", "30")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, _, liquidity := AddLiquidity(cross(cur), alice(), id0, id1, "30",
		math.I64(400_000), math.I64(400_000), uint256.Zero(), uint256.Zero(), alice())
	testing.SetRealm(testing.NewUserRealm(alice()))
	a0, a1 := RemoveLiquidity(cross(cur), alice(), poolId, liquidity, uint256.Zero(), uint256.Zero(), alice())
	if a0.IsZero() || a1.IsZero() {
		t.Fatal("no shares returned")
	}
	if LpSupply(poolId).String() != "1000" {
		t.Fatalf("locked liquidity: %s", LpSupply(poolId).String())
	}
}

func TestMarketLifecycleHooksHaltsSwaps(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("hook-yes", "hook-no", "hook")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "hook", "market-1", nowUnix()+3600, true, feeDefault())
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "hook",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice())
	fee := CurrentFeeBps(poolId, nowUnix())
	if fee <= 0 || fee > 300 {
		t.Fatalf("fee: %d", fee)
	}
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	SyncMarket(cross(cur), poolId, nowUnix()+3600, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "swap after resolve", func() {
		SwapExactIn(cross(cur), alice(), poolId, math.I64(100), uint256.Zero(), true, alice())
	})
}

func TestRenderAndTwapViews(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("view-yes", "view-no", "30")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "30",
		math.I64(400_000), math.I64(400_000), uint256.Zero(), uint256.Zero(), alice())
	start := nowUnix()
	if TimestampLast(poolId) != start {
		t.Fatalf("timestamp: %d", TimestampLast(poolId))
	}
	checkpoint := CumulativeAt(poolId, start)
	testing.SkipHeights(720)
	SwapExactIn(cross(cur), alice(), poolId, math.I64(4_000), uint256.Zero(), true, alice())
	twap := TwapBps(poolId, checkpoint, start, nowUnix())
	if twap < 1 || twap > 9999 {
		t.Fatalf("twap: %d", twap)
	}
	if out := Render(""); out == "" {
		t.Fatal("empty render")
	}
	if out := Render(poolId); out == "" {
		t.Fatal("empty pool render")
	}
}

func TestUnknownPoolPanics(cur realm, t *testing.T) {
	resetRealm()
	// A panic inside the same realm is caught by defer and recover, not by
	// revive, which only observes cross boundary aborts.
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("expected panic for an unknown pool")
		}
	}()
	SpotPriceBps("missing")
}

func TestFeeIdAndLpIdHelpers(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, fee, poolId := PoolKey("b-id", "a-id", "fee-tier")
	if id0 != "a-id" || id1 != "b-id" || fee != "fee-tier" {
		t.Fatalf("canonical order: %s %s %s", id0, id1, fee)
	}
	if poolId != PoolIdOf(id0, id1, fee) {
		t.Fatal("pool id mismatch")
	}
}

// The pool id hashed the two ids and the fee tier joined by "|", so ids or a fee
// tier that contain the separator named the same pool, and the same LP token, as
// another pair. Each field now carries its length.
func TestPoolIdKeepsFieldsApart(cur realm, t *testing.T) {
	if PoolIdOf("a|b", "c", "30") == PoolIdOf("a", "b|c", "30") {
		t.Fatal("the ids of two pairs share a pool")
	}
	if PoolIdOf("a", "b", "c|30") == PoolIdOf("a", "b|c", "30") {
		t.Fatal("a fee tier and an id share a pool")
	}
}

func feeDefault() feehook.Config {
	return feehook.DefaultConfig()
}
