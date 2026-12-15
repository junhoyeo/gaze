package pamm

import (
	"testing"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// GetMarket hands out a copy of the market record. Another realm that writes
// to the copy, here through the uint256 method that would otherwise write to
// this realm's storage, leaves the stored market as it was.
func TestGetMarketReturnsACopy(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Copied market", alice(), CollateralUgnot,
		nowUnix()+3600, false)

	testing.SetRealm(testing.NewCodeRealm(shares.RouterPath))
	GetMarket(marketId).CollateralLocked.SetUint64(987654321)
	if locked := MarketInfo(marketId).CollateralLocked; !locked.IsZero() {
		t.Fatalf("stored locked collateral changed to %s", locked.String())
	}
}
