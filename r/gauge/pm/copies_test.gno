package pm

import (
	"testing"
)

// TestGetMarketReturnsACopy checks that a caller in another realm cannot change a
// market through the record GetMarket returns. On the stored record, a uint256
// method such as SetUint64 writes the pot and the payout per share of the market.
func TestGetMarketReturnsACopy(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Copied market", alice(), nowUnix()+3600, true)
	fund(100_000)
	BuyYes(cross(cur), marketId, 100_000, alice())

	testing.SetRealm(testing.NewCodeRealm("gno.land/r/test/reader"))
	m := GetMarket(marketId)
	m.Pot.SetUint64(987654321)
	m.PayoutPerShare.SetUint64(987654321)

	stored := markets.Get(marketId).(*Market)
	if stored.Pot.String() != "100000" || !stored.PayoutPerShare.IsZero() {
		t.Fatalf("a caller rewrote the stored market: pot %s, payout per share %s",
			stored.Pot.String(), stored.PayoutPerShare.String())
	}
}
