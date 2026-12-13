package pamm

import (
	"chain/runtime"
	"strconv"
	"testing"

	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/shares"
)

// Resolve, CloseMarket, and every fee policy change update the pool of each
// fee tier of a market in one message. Before these checks any caller appended
// any string to the tiers of any market, even one that did not exist yet, and
// about 20,000 tiers put Resolve above the block gas limit.

// A user can neither register a fee tier nor open a pool directly. A deployment
// realm can, for a market that exists.
func TestOnlyDeploymentRealmsRegisterFeeTiers(cur realm, t *testing.T) {
	resetRealm()
	desc := "Fee tier registry market"
	marketId := GetMarketId(desc, alice(), CollateralUgnot)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "a user registers a tier before the market exists", "UNAUTHORIZED", func() {
		RegisterFeeId(cross(cur), marketId, "attacker-tier")
	})
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	mustAbortWith(t, "a tier of a market that does not exist", "NOT_FOUND", func() {
		RegisterFeeId(cross(cur), marketId, "30")
	})

	testing.SetRealm(testing.NewUserRealm(alice()))
	CreateMarket(cross(cur), desc, alice(), CollateralUgnot, nowUnix()+3600, true)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbortWith(t, "a user registers a tier", "UNAUTHORIZED", func() {
		RegisterFeeId(cross(cur), marketId, "attacker-tier")
	})
	mustAbortWith(t, "a user opens a pool", "UNAUTHORIZED", func() {
		EnsurePool(cross(cur), marketId, "attacker-tier")
	})
	testing.SetRealm(runtime.NewRealm(bob(), "gno.land/e/"+bob().String()+"/run"))
	mustAbortWith(t, "a script opens a pool", "UNAUTHORIZED", func() {
		EnsurePool(cross(cur), marketId, "attacker-tier")
	})
	if len(feeList(marketId)) != 0 {
		t.Fatalf("refused calls registered tiers: %v", feeList(marketId))
	}

	testing.SetRealm(testing.NewCodeRealm(shares.PmRouterPath))
	RegisterFeeId(cross(cur), marketId, "30")
	poolId := EnsurePool(cross(cur), marketId, "50")
	if !amm.Exists(poolId) || len(feeList(marketId)) != 2 || canonicalFeeId(marketId) != "30" {
		t.Fatalf("tiers registered by a deployment realm: %v", feeList(marketId))
	}
}

// The registry stores the tiers of a market as one comma separated string, so
// a fee id is refused when it is empty or holds a comma. Before the check one
// call with commas registered thousands of tiers.
func TestFeeIdIsOneTier(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Fee id format market", alice(), CollateralUgnot,
		nowUnix()+3600, true)
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	mustAbortWith(t, "a list of tiers", "VALIDATION invalid fee id", func() {
		RegisterFeeId(cross(cur), marketId, "1000,1001,1002")
	})
	mustAbortWith(t, "an empty tier", "VALIDATION invalid fee id", func() {
		RegisterFeeId(cross(cur), marketId, "")
	})
	mustAbortWith(t, "a pool on a list of tiers", "VALIDATION invalid fee id", func() {
		EnsurePool(cross(cur), marketId, "30,50")
	})
	if len(feeList(marketId)) != 0 {
		t.Fatalf("refused ids were registered: %v", feeList(marketId))
	}
}

// A market keeps at most MaxFeeTiers tiers, whichever path adds them, and
// Resolve reaches the pool of each one.
func TestFeeTiersPerMarketAreCapped(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Fee tier cap market", alice(), CollateralUgnot,
		nowUnix()+5, true)
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	pools := []string{}
	for i := 0; i < MaxFeeTiers; i++ {
		pools = append(pools, EnsurePool(cross(cur), marketId, strconv.Itoa(10+i)))
	}
	// A tier the market already has is not a new tier.
	RegisterFeeId(cross(cur), marketId, "10")
	mustAbortWith(t, "a tier past the cap", "STATE market has the maximum number of fee tiers", func() {
		RegisterFeeId(cross(cur), marketId, "99")
	})
	mustAbortWith(t, "a pool past the cap", "STATE market has the maximum number of fee tiers", func() {
		EnsurePool(cross(cur), marketId, "99")
	})
	testing.SetRealm(testing.NewUserRealm(bob()))
	fund(cur, t, 10_000)
	mustAbortWith(t, "liquidity past the cap", "STATE market has the maximum number of fee tiers", func() {
		SplitAndAddLiquidity(cross(cur), marketId, 10_000, "99", 0, 0, 0, bob(), 0)
	})
	noFunds()
	if len(feeList(marketId)) != MaxFeeTiers {
		t.Fatalf("tiers: %v", feeList(marketId))
	}

	testing.SkipHeights(2)
	testing.SetRealm(testing.NewUserRealm(alice()))
	Resolve(cross(cur), marketId, true)
	for _, poolId := range pools {
		if !amm.GetPool(poolId).Hook.State.Resolved {
			t.Fatalf("pool %s missed the resolution", poolId)
		}
	}
}
