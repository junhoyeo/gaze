package resolver

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt/proofs"
)

// The tests below check that a caller in another realm cannot change a market
// through the records that the views return. On a stored record, a uint256
// method such as SetUint64 writes the threshold, the bounds, or the reported and
// verified values of the market.

const readerRealm = "gno.land/r/test/reader"

func TestGetMarketReturnsACopy(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), uniqueLabel("Copied oracle record"), Range, GTE,
		"100", "200", nowUnix()+3600, 0, true)
	SubmitReport(cross(cur), marketId, "150", "7", "")

	testing.SetRealm(testing.NewCodeRealm(readerRealm))
	m := GetMarket(marketId)
	m.Threshold.SetUint64(987654321)
	m.Upper.SetUint64(987654321)
	m.Report.Value.SetUint64(987654321)
	m.Report.ValueB.SetUint64(987654321)

	stored := markets.Get(marketId).(*Market)
	if stored.Threshold.String() != "100" || stored.Upper.String() != "200" ||
		stored.Report.Value.String() != "150" || stored.Report.ValueB.String() != "7" {
		t.Fatalf("a caller rewrote the stored market: threshold %s, upper %s, value %s, value b %s",
			stored.Threshold.String(), stored.Upper.String(), stored.Report.Value.String(),
			stored.Report.ValueB.String())
	}
}

func TestStorageConditionOfReturnsACopy(cur realm, t *testing.T) {
	resetBoth()
	testing.SetRealm(testing.NewUserRealm(alice()))
	snapshot := proofsPolygon()
	marketId, _ := CreateStorageMarket(cross(cur), uniqueLabel("Copied storage binding"), 137,
		snapshot.Account, snapshot.SlotKeys[0], snapshot.BlockNumber, GTE, "1", "2",
		nowUnix()+7200, 0, true)

	testing.SetRealm(testing.NewCodeRealm(readerRealm))
	condition, _ := StorageConditionOf(marketId)
	condition.Threshold.SetUint64(987654321)
	condition.Upper.SetUint64(987654321)
	condition.Value.SetUint64(987654321)

	stored := storageConditions.Get(marketId).(*StorageCondition)
	if stored.Threshold.String() != "1" || stored.Upper.String() != "2" || !stored.Value.IsZero() {
		t.Fatalf("a caller rewrote the stored binding: threshold %s, upper %s, value %s",
			stored.Threshold.String(), stored.Upper.String(), stored.Value.String())
	}
}

func TestTwapConditionOfReturnsACopy(cur realm, t *testing.T) {
	resetBoth()
	testing.SetRealm(testing.NewUserRealm(alice()))
	a := proofs.EthereumPairA
	b := proofs.EthereumPairB
	marketId, _ := CreateTwapMarket(cross(cur), uniqueLabel("Copied average binding"), 1, a.Account,
		a.SlotKeys[2], a.SlotKeys[0], a.BlockNumber, b.BlockNumber, 12, GTE, "3", "4",
		nowUnix()+7200, 0, true)

	testing.SetRealm(testing.NewCodeRealm(readerRealm))
	condition, _ := TwapConditionOf(marketId)
	condition.Threshold.SetUint64(987654321)
	condition.Upper.SetUint64(987654321)
	condition.Average.SetUint64(987654321)
	condition.Price.SetUint64(987654321)

	stored := twapConditions.Get(marketId).(*TwapCondition)
	if stored.Threshold.String() != "3" || stored.Upper.String() != "4" ||
		!stored.Average.IsZero() || !stored.Price.IsZero() {
		t.Fatalf("a caller rewrote the stored binding: threshold %s, upper %s, average %s, price %s",
			stored.Threshold.String(), stored.Upper.String(), stored.Average.String(), stored.Price.String())
	}
}

func TestPayoutConditionOfReturnsACopy(cur realm, t *testing.T) {
	resetBoth()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId := openPayoutMarket(cur, "Copied payout binding", resolvedYesCondition)

	testing.SetRealm(testing.NewCodeRealm(readerRealm))
	condition, _ := PayoutConditionOf(marketId)
	condition.Threshold.SetUint64(987654321)
	condition.Numerator.SetUint64(987654321)
	condition.Denominator.SetUint64(987654321)

	stored := payoutConditions.Get(marketId).(*PayoutCondition)
	if !stored.Threshold.Eq(math.Q()) || !stored.Numerator.IsZero() || !stored.Denominator.IsZero() {
		t.Fatalf("a caller rewrote the stored binding: threshold %s, numerator %s, denominator %s",
			stored.Threshold.String(), stored.Numerator.String(), stored.Denominator.String())
	}
}
