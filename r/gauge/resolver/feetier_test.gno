package resolver

import (
	"testing"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
)

// Finalize settles through pamm.Resolve, which updates the pool of every fee
// tier of the market. A stranger cannot append tiers to a market of this realm,
// which before the check raised the gas of the settlement with every tier.
func TestStrangerCannotAddFeeTiers(cur realm, t *testing.T) {
	resetBoth()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	m, _ := CreateMarket(cross(cur), uniqueLabel("Fee tiers of a resolver market"), Scalar, GTE,
		math.I64(1), uint256.Zero(), nowUnix()+3600, 0, false)
	SubmitReport(cross(cur), m, math.I64(2), uint256.Zero(), "")

	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "a stranger registers a fee tier", func() {
		pamm.RegisterFeeId(cross(cur), m, "x0")
	})
	mustAbort(t, "a stranger opens a pool", func() {
		pamm.EnsurePool(cross(cur), m, "x0")
	})
	testing.SkipHeights(1000)
	if !Finalize(cross(cur), m) {
		t.Fatal("the market did not settle YES")
	}
}
