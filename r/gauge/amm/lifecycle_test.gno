package amm

import (
	"testing"

	"gno.land/p/gauge/feehook"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

// TestUserCannotReopenAResolvedPool covers the lifecycle of a resolved pool.
// SyncMarket takes only primitive arguments, so a plain MsgCall reaches it. A
// caller that marked a resolved pool unresolved with a far close would reopen
// trading and swap worthless losing shares for the winning shares of the
// liquidity providers. A user and a realm outside the market lifecycle both
// abort, and the pool stays halted.
func TestUserCannotReopenAResolvedPool(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("reopen-yes", "reopen-no", "hook")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	closeAt := nowUnix() + 30
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "hook", "market-reopen", closeAt, true, feeDefault(), nowUnix())
	testing.SetRealm(testing.NewUserRealm(alice()))
	AddLiquidity(cross(cur), alice(), id0, id1, "hook",
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), alice(), nowUnix())
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	SyncMarket(cross(cur), poolId, closeAt, true)

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "user reopens the pool", func() {
		SyncMarket(cross(cur), poolId, nowUnix()+1_000_000, false)
	})
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	mustAbort(t, "router reopens the pool", func() {
		SyncMarket(cross(cur), poolId, nowUnix()+1_000_000, false)
	})

	if _, close := CloseWindowOf(poolId); close != closeAt {
		t.Fatalf("close: %d", close)
	}
	if CurrentFeeBps(poolId, nowUnix()) <= math.BPS {
		t.Fatal("the resolved pool is no longer halted")
	}
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "swap on the resolved pool", func() {
		SwapExactIn(cross(cur), alice(), poolId, math.I64(100), uint256.Zero(), true, alice(), nowUnix(), 1)
	})
}

// TestOnlyTheMarketRealmOpensAPoolMarket covers the registration of the fee
// policy of a pool. A caller that opened the hook before pamm would choose the
// close and the fees of the pool. A user and a realm outside the market
// lifecycle both abort and leave the pool without a policy, so the market
// realm still registers its own.
func TestOnlyTheMarketRealmOpensAPoolMarket(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("open-yes", "open-no", "hook")
	noFees := feehook.Config{}

	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "user opens the market", func() {
		OpenMarket(cross(cur), id0, id1, "hook", "market-open", nowUnix()+1_000_000, true, noFees, nowUnix())
	})
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	mustAbort(t, "router opens the market", func() {
		OpenMarket(cross(cur), id0, id1, "hook", "market-open", nowUnix()+1_000_000, true, noFees, nowUnix())
	})
	if HasHook(poolId) {
		t.Fatal("a rejected caller registered the pool policy")
	}

	closeAt := nowUnix() + 3600
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	OpenMarket(cross(cur), id0, id1, "hook", "market-open", closeAt, true, feeDefault(), nowUnix())
	if !HasHook(poolId) || MarketIdOf(poolId) != "market-open" {
		t.Fatal("the market realm did not register the pool policy")
	}
	if _, close := CloseWindowOf(poolId); close != closeAt {
		t.Fatalf("close: %d", close)
	}
	if MaxPriceImpactBps(poolId) != feeDefault().MaxPriceImpactBps {
		t.Fatalf("price impact ceiling: %d", MaxPriceImpactBps(poolId))
	}
}
