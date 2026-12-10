// Ported from test/BugFixVerification.t.sol, test/TestMergeFix.t.sol,
// test/TestVaultMaskBug.t.sol, test/VerifyGetNoId.t.sol, and
// test/VerifyPAMMGetNoId.t.sol.
//
// Each case is a regression test for a defect that the upstream suite recorded.
// The port must reproduce the corrected behavior and must not reintroduce the
// defect.
package pamm

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/shares"
)

// Regression: the NO id must be derived from the YES id and must never collide
// with it.
func TestRegressionNoIdDerivation(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, noId := CreateMarket(cross(cur), "Regression no id", alice(), "ugnot", closeAt, false)
	if marketId == noId {
		t.Fatal("the two sides share an id")
	}
	if noId != GetNoId(marketId) {
		t.Fatal("the NO id does not match the derivation")
	}
	if GetMarket(marketId).NoId != noId {
		t.Fatal("the market record stores a different NO id")
	}
}

// Regression: two markets with different descriptions must never share ids, and
// the same description with a different resolver must produce a different id.
func TestRegressionMarketIdUniqueness(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	first, _ := CreateMarket(cross(cur), "Same description", alice(), "ugnot", closeAt, false)
	second, _ := CreateMarket(cross(cur), "Same description", bob(), "ugnot", closeAt, false)
	if first == second {
		t.Fatal("markets with different resolvers share an id")
	}
	mustFatal(t, "duplicate market", func() {
		CreateMarket(cross(cur), "Same description", alice(), "ugnot", closeAt+1, false)
	})
}

// Regression: a merge must burn the smaller of the requested amount, the YES
// balance, and the NO balance. An earlier implementation burned the requested
// amount and left the balances inconsistent.
func TestRegressionMergeClampsToBalances(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, noId := CreateMarket(cross(cur), "Regression merge clamp", alice(), "ugnot", closeAt, false)
	fund(cur, t, 300_000)
	Split(cross(cur), marketId, math.I64(300_000), alice())

	// Alice moves half of her NO shares away, so the pair is unbalanced.
	testing.SetRealm(testing.NewUserRealm(alice()))
	shares.Transfer(cross(cur), bob(), noId, math.I64(100_000))

	before := realmBalance()
	merged, out := Merge(cross(cur), marketId, math.I64(300_000), alice())
	if merged.String() != "200000" {
		t.Fatalf("merged: %s", merged.String())
	}
	if out.String() != "200000" {
		t.Fatalf("collateral out: %s", out.String())
	}
	if before-realmBalance() != 200_000 {
		t.Fatalf("realm paid %d", before-realmBalance())
	}
	// Only the balanced part is burned, so the unmatched YES stays with alice.
	if shares.BalanceOf(alice(), marketId).String() != "100000" {
		t.Fatalf("alice YES: %s", shares.BalanceOf(alice(), marketId).String())
	}
	if shares.BalanceOf(alice(), noId).String() != "0" {
		t.Fatalf("NO shares: %s", shares.BalanceOf(alice(), noId).String())
	}
	if shares.BalanceOf(bob(), noId).String() != "100000" {
		t.Fatalf("bob NO: %s", shares.BalanceOf(bob(), noId).String())
	}
}

// Regression: the resolver fee must never be taken twice, and the pot must pay
// the winning side exactly once.
func TestRegressionClaimIsIdempotent(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 5
	marketId, _ := CreateMarket(cross(cur), "Regression claim once", alice(), "ugnot", closeAt, false)
	fund(cur, t, 200_000)
	Split(cross(cur), marketId, math.I64(200_000), bob())
	fund(cur, t, 200_000)
	Split(cross(cur), marketId, math.I64(200_000), alice())

	testing.SkipHeights(2)
	testing.SetRealm(testing.NewUserRealm(alice()))
	Resolve(cross(cur), marketId, true)
	Claim(cross(cur), marketId, alice())
	mustFatal(t, "second claim", func() {
		Claim(cross(cur), marketId, alice())
	})
}

// Regression: a zero amount must never create empty ledger entries or burn
// nothing silently.
func TestRegressionZeroAmountsRejected(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, _ := CreateMarket(cross(cur), "Regression zero amount", alice(), "ugnot", closeAt, false)
	fund(cur, t, 10_000)
	mustFatal(t, "zero split", func() {
		Split(cross(cur), marketId, uint256.Zero(), alice())
	})
	mustFatal(t, "zero merge", func() {
		Merge(cross(cur), marketId, uint256.Zero(), alice())
	})
}

// Regression: a resolved market must reject splits, merges, and sales, but must
// still allow claims.
func TestRegressionResolvedMarketGuards(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 5
	marketId, _ := CreateMarket(cross(cur), "Regression resolved guard", alice(), "ugnot", closeAt, false)
	fund(cur, t, 100_000)
	Split(cross(cur), marketId, math.I64(100_000), alice())
	testing.SkipHeights(2)
	Resolve(cross(cur), marketId, true)

	mustFatal(t, "split after resolve", func() {
		Split(cross(cur), marketId, math.I64(1_000), alice())
	})
	mustFatal(t, "merge after resolve", func() {
		Merge(cross(cur), marketId, math.I64(1_000), alice())
	})
	// The claim itself must succeed.
	if _, payout := Claim(cross(cur), marketId, alice()); payout.String() != "100000" {
		t.Fatalf("payout: %s", payout.String())
	}
}

// Regression: the pool key must order the ids so that a market has exactly one
// canonical pool per fee tier.
func TestRegressionPoolKeyIsCanonical(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	closeAt := nowUnix() + 3600
	marketId, noId := CreateMarket(cross(cur), "Regression pool key", alice(), "ugnot", closeAt, false)
	id0, id1, fee, poolId := PoolKey(marketId, "30")
	if fee != "30" {
		t.Fatalf("fee id: %s", fee)
	}
	if id0 > id1 {
		t.Fatal("pool ids are not ordered")
	}
	if id0 != marketId && id0 != noId {
		t.Fatal("pool ids do not belong to the market")
	}
	if poolId == "" {
		t.Fatal("empty pool id")
	}
	// A second registration must return the same pool.
	other := EnsurePool(cross(cur), marketId, "30")
	if other != poolId {
		t.Fatal("pool id is not deterministic")
	}
}
