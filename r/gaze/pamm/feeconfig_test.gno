package pamm

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// TestFeeConfigDefaultsAndOverrides covers the policy store that PMFeeHook.sol
// keeps: a default policy, a per market override, and a view for each.
func TestFeeConfigDefaultsAndOverrides(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	if FeeAdmin() != alice() {
		t.Fatalf("fee admin: %s", FeeAdmin().String())
	}

	// Without a change the constructor defaults of the hook apply.
	def := GetDefaultFeeConfig()
	if def.MaxPriceImpactBps != feehook.DefaultConfig().MaxPriceImpactBps {
		t.Fatalf("default policy: %d", def.MaxPriceImpactBps)
	}

	cfg := feehook.DefaultConfig()
	cfg.MaxFeeBps = 120
	cfg.FeeCapBps = 400
	SetDefaultFeeConfig(cross(cur), cfg)
	if GetDefaultFeeConfig().MaxFeeBps != 120 {
		t.Fatal("default policy was not stored")
	}

	marketId, _ := CreateMarket(cross(cur), "Fee config market", alice(), CollateralUgnot,
		nowUnix()+7200, false)
	if HasMarketFeeConfig(marketId) {
		t.Fatal("a fresh market reports an override")
	}
	if GetMarketFeeConfig(marketId).MaxFeeBps != 120 {
		t.Fatal("a fresh market does not follow the default")
	}

	// The market realm owns the pool policy, so it can override one market.
	marketCfg := feehook.DefaultConfig()
	marketCfg.MinFeeBps = 25
	marketCfg.MaxFeeBps = 200
	marketCfg.FeeCapBps = 500
	SetMarketFeeConfig(cross(cur), marketId, marketCfg)
	if !HasMarketFeeConfig(marketId) {
		t.Fatal("the override was not stored")
	}
	if GetMarketFeeConfig(marketId).MinFeeBps != 25 {
		t.Fatal("the override was not returned")
	}
	// Another market still follows the default.
	other, _ := CreateMarket(cross(cur), "Fee config other", alice(), CollateralUgnot,
		nowUnix()+7200, false)
	if GetMarketFeeConfig(other).MinFeeBps != 10 {
		t.Fatal("the override leaked to another market")
	}

	// Clearing returns the market to the default.
	ClearMarketFeeConfig(cross(cur), marketId)
	if HasMarketFeeConfig(marketId) {
		t.Fatal("the override survived the clear")
	}
	if GetMarketFeeConfig(marketId).MinFeeBps != 10 {
		t.Fatal("the market did not fall back to the default")
	}
}

// TestFeeConfigReachesThePool covers a policy change that is pushed into a live
// pool, and the launch window rebase that follows it.
func TestFeeConfigReachesThePool(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Fee push market", alice(), CollateralUgnot,
		nowUnix()+7200, false)
	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	poolId := EnsurePool(cross(cur), marketId, "30")
	testing.SetRealm(testing.NewUserRealm(alice()))

	before := amm.CurrentFeeBps(poolId, nowUnix())
	cfg := GetMarketFeeConfig(marketId)
	cfg.MinFeeBps = 60
	cfg.MaxFeeBps = 90
	cfg.FeeCapBps = 300
	cfg.Flags = cfg.Flags &^ feehook.FlagBootstrap
	SetMarketFeeConfig(cross(cur), marketId, cfg)
	after := amm.CurrentFeeBps(poolId, nowUnix())
	if after < 60 {
		t.Fatalf("the pool fee did not follow the override: %d then %d", before, after)
	}

	// The launch window can be rebased from the market realm.
	AdjustBootstrapStart(cross(cur), marketId, "30", 4_242)
	if amm.BootstrapStartOf(poolId) != 4_242 {
		t.Fatalf("bootstrap start: %d", amm.BootstrapStartOf(poolId))
	}

	closeWindow := GetCloseWindow(marketId)
	if closeWindow != cfg.CloseWindow {
		t.Fatalf("close window: %d", closeWindow)
	}
}

// TestFeeConfigValidation covers the guard against a policy that could not be
// evaluated.
func TestFeeConfigValidation(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))

	bad := feehook.DefaultConfig()
	bad.MinFeeBps = 500
	bad.MaxFeeBps = 100
	mustFatal(t, "minimum above maximum", func() {
		SetDefaultFeeConfig(cross(cur), bad)
	})

	bad = feehook.DefaultConfig()
	bad.FeeCapBps = 200
	bad.MaxFeeBps = 300
	mustFatal(t, "cap below the maximum fee", func() {
		SetDefaultFeeConfig(cross(cur), bad)
	})

	bad = feehook.DefaultConfig()
	bad.MaxPriceImpactBps = 20_000
	mustFatal(t, "price impact above the scale", func() {
		SetDefaultFeeConfig(cross(cur), bad)
	})
}

// TestFeeConfigIsAdminOnly covers the access control. The deploying account
// holds the role, and a later caller is refused.
func TestFeeConfigIsAdminOnly(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))

	cfg := feehook.DefaultConfig()
	cfg.MaxFeeBps = 500
	cfg.FeeCapBps = 900

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustFatal(t, "non admin default policy", func() {
		SetDefaultFeeConfig(cross(cur), cfg)
	})
	mustFatal(t, "non admin market policy", func() {
		SetMarketFeeConfig(cross(cur), "any", cfg)
	})
	if GetDefaultFeeConfig().MaxFeeBps != feehook.DefaultConfig().MaxFeeBps {
		t.Fatal("a refused call changed the policy")
	}

	// The admin can hand the role over.
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetFeeAdmin(cross(cur), bob())
	if FeeAdmin() != bob() {
		t.Fatalf("new admin: %s", FeeAdmin().String())
	}
	testing.SetRealm(testing.NewUserRealm(bob()))
	SetDefaultFeeConfig(cross(cur), cfg)
	if GetDefaultFeeConfig().MaxFeeBps != 500 {
		t.Fatal("the new admin could not set the policy")
	}
	SetFeeAdmin(cross(cur), alice())
	_ = math.BPS
}
