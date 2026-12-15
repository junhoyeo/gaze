package pmrouter

import (
	"testing"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
)

// TestGetMarketOrPanicReturnsACopy checks that a caller cannot change the market
// realm's storage through the record GetMarketOrPanic returns. This realm is
// itself another realm to the market realm, and on the stored record a uint256
// method such as SetUint64 writes the collateral that the market has locked.
func TestGetMarketOrPanicReturnsACopy(cur realm, t *testing.T) {
	resetRealm()
	marketId := newMarket(cur, t, "Copied order market", 10_000)
	eqUint(t, "locked collateral before", pamm.MarketInfo(marketId).CollateralLocked, 10_000)

	m := GetMarketOrPanic(marketId)
	m.CollateralLocked.SetUint64(987654321)

	eqUint(t, "locked collateral after", pamm.MarketInfo(marketId).CollateralLocked, 10_000)
}
