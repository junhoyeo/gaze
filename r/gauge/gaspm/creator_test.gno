package gaspm

import (
	"chain"
	"chain/runtime"
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
)

// Every constructor opens the market for its immediate caller, which the market
// realm records as the creator: a plain constructor, a create-and-buy
// constructor that the caller pays, and a batch that a script sends.
func TestMarketsAreOpenedForTheCaller(cur realm, t *testing.T) {
	prepare(cur, t, []int64{100})
	testing.SetRealm(testing.NewUserRealm(alice()))
	plain, _ := CreateMarket(cross(cur), "Creator of a plain market", GTE, math.I64(10), uint256.Zero(), 1,
		nowUnix()+3600)

	testing.SetRealm(testing.NewUserRealm(bob()))
	fundFactory(11_000)
	bought, _ := CreateMarketAndBuy(cross(cur), "Creator of a bought market", GTE, "10", "0", 1,
		nowUnix()+3600, 10_000, true, 1_000, "30")

	testing.SetRealm(runtime.NewRealm(bob(), "gno.land/e/"+bob().String()+"/run"))
	testing.SetOriginSend(chain.NewCoins())
	batch := batchOfOne(cur, "Creator of a batch market")

	if pamm.CreatorOf(plain) != alice() || pamm.CreatorOf(bought) != bob() || pamm.CreatorOf(batch[0]) != bob() {
		t.Fatalf("creators: plain %s, bought %s, batch %s", pamm.CreatorOf(plain), pamm.CreatorOf(bought),
			pamm.CreatorOf(batch[0]))
	}
	if pamm.ResolverOf(plain) != factoryAddr() {
		t.Fatalf("the factory is not the resolver: %s", pamm.ResolverOf(plain))
	}
}
