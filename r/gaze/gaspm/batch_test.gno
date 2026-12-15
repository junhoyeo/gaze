package gaspm

import (
	"chain"
	"chain/banker"
	"chain/runtime"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
)

// coinOf returns the collateral balance of an account.
func coinOf(who address) int64 {
	return banker.NewReadonlyBanker().GetCoin(who, Denom)
}

// batchOfOne asks BatchCreate for one GTE market.
func batchOfOne(cur realm, description string) []string {
	return BatchCreate(cross(cur), []Kind{GTE}, []string{description}, []*uint256.Uint{math.I64(1)},
		[]*uint256.Uint{uint256.Zero()}, []int{1}, []int64{nowUnix() + 3600})
}

// TestBatchCreateActsForItsCaller covers the creation rule and the reward of a
// batch. The caller of BatchCreate creates the markets, so it earns the
// creation reward once per cooldown, as with CreateMarket, and the owner can
// batch while public creation is off. Before the change the factory created
// the markets as itself: it paid the reward to itself, which restarted the
// cooldown without paying anyone, and it refused the owner's batch.
func TestBatchCreateActsForItsCaller(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	SetReward(cross(cur), 1_000, 3600)
	testing.IssueCoins(factoryAddr(), chain.NewCoins(chain.NewCoin(Denom, 5_000)))
	testing.SkipHeights(1000)

	// A batch of two pays one reward, to the script's caller.
	script := runtime.NewRealm(bob(), "gno.land/e/"+bob().String()+"/run")
	testing.SetRealm(script)
	bobBefore := coinOf(bob())
	BatchCreate(cross(cur), []Kind{GTE, LTE}, []string{"Batch reward one", "Batch reward two"},
		[]*uint256.Uint{math.I64(1), math.I64(1)}, []*uint256.Uint{uint256.Zero(), uint256.Zero()},
		[]int{1, 1}, []int64{nowUnix() + 3600, nowUnix() + 3600})
	if got := coinOf(bob()) - bobBefore; got != 1_000 || factoryBalance() != 4_000 {
		t.Fatalf("after the batch: bob received %d, the factory holds %d", got, factoryBalance())
	}

	// The cooldown that started with that reward holds for the next creator.
	testing.SetRealm(testing.NewUserRealm(alice()))
	aliceBefore := coinOf(alice())
	CreateMarket(cross(cur), "Batch reward single", GTE, "1", "0", 1, nowUnix()+3600)
	if got := coinOf(alice()) - aliceBefore; got != 0 || factoryBalance() != 4_000 {
		t.Fatalf("a creation inside the cooldown paid %d", got)
	}

	SetPublicCreation(cross(cur), false)
	if ids := batchOfOne(cur, "Batch by the owner"); len(ids) != 1 {
		t.Fatalf("the owner's batch created %d markets", len(ids))
	}
	testing.SetRealm(script)
	mustAbortWith(t, "a stranger batches while creation is restricted", "creation is restricted", func() {
		batchOfOne(cur, "Batch by a stranger")
	})
}
