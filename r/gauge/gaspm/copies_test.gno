package gaspm

import (
	"testing"

	"gno.land/p/gauge/math"
)

// TestInfoReturnsACopy checks that a caller in another realm cannot change a
// market through the record Info returns. On the stored record, a uint256 method
// such as SetUint64 writes the band and the start value that settlement reads.
func TestInfoReturnsACopy(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	Init(cross(cur))
	AddReporter(cross(cur), alice())
	feed(cur, t, []int64{30})
	marketId, _ := CreateMarket(cross(cur), "Copied metric market", RangeMarket, math.I64(20),
		math.I64(40), 3, nowUnix()+3600)

	testing.SetRealm(testing.NewCodeRealm("gno.land/r/test/reader"))
	m := Info(marketId)
	m.Threshold.SetUint64(987654321)
	m.Upper.SetUint64(987654321)
	m.StartValue.SetUint64(987654321)

	stored := markets.Get(marketId).(*Market)
	if stored.Threshold.String() != "20" || stored.Upper.String() != "40" ||
		stored.StartValue.String() != "30" {
		t.Fatalf("a caller rewrote the stored market: threshold %s, upper %s, start value %s",
			stored.Threshold.String(), stored.Upper.String(), stored.StartValue.String())
	}
}
