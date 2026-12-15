package resolver

import (
	"testing"
	"time"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
)

func resetRealm() {
	markets = avl.NewTree()
	marketIndex = avl.NewTree()
	marketCount = 0
	relayers = avl.NewTree()
	requireSig = false
}

func alice() address {
	return testutils.TestAddress("alice")
}

func bob() address {
	return testutils.TestAddress("bob")
}

// setTime moves the block time to a unix second, one block later. The realm of
// the test stays, and a test sets it again before a call that reads the caller.
func setTime(unix int64) {
	ctx := testing.GetContext()
	testing.SetContext(testing.Context{Height: ctx.Height + 1, Time: time.Unix(unix, 0)})
}

func mustAbort(t *testing.T, label string, fn func()) {
	t.Helper()
	if exc := revive(fn); exc == nil {
		t.Fatalf("%s: expected abort", label)
	}
}

func TestScalarGreaterThanSettles(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Scalar oracle market", Scalar, GT,
		"100", "0", nowUnix()+3600, 0, true)

	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, "150", "0", "")
	if IsResolved(marketId) {
		t.Fatal("market resolved before finalization")
	}
	outcome := Finalize(cross(cur), marketId)
	if !outcome {
		t.Fatal("expected YES outcome")
	}
	if !IsResolved(marketId) || !OutcomeOf(marketId) {
		t.Fatal("cross realm query did not see the outcome")
	}
	if resolved, yes := pamm.ResolvedOf(marketId); !resolved || !yes {
		t.Fatal("collateral market not resolved")
	}
}

func TestScalarLessThanFails(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Scalar false market", Scalar, GT,
		"100", "0", nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, "99", "0", "")
	if _, _, _, ready := Preview(marketId); ready {
		t.Fatal("a provisional NO cannot settle early")
	}
	mustAbort(t, "premature NO", func() { Finalize(cross(cur), marketId) })
	testing.SkipHeights(1201)
	if _, _, _, ready := Preview(marketId); !ready {
		t.Fatal("a NO report should settle at the deadline")
	}
	if Finalize(cross(cur), marketId) {
		t.Fatal("expected NO outcome")
	}
}

func TestRatioCondition(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	// Threshold is scaled by 1e18: 1.5x equals 1.5e18.
	threshold := math.ParseDecimal("1500000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Ratio oracle market", Ratio, GTE,
		threshold.String(), "0", nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, "3", "2", "")
	if !Finalize(cross(cur), marketId) {
		t.Fatal("ratio of 1.5 should satisfy the 1.5 threshold")
	}
}

func TestBooleanCondition(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Boolean oracle market", Boolean, EQ,
		"1", "0", nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, "2", "0", "")
	if !Finalize(cross(cur), marketId) {
		t.Fatal("any nonzero value should satisfy EQ 1")
	}
	id, _ := CreateMarket(cross(cur), "Boolean false", Boolean, EQ,
		"0", "0", nowUnix()+3600, 0, true)
	SubmitReport(cross(cur), id, "0", "0", "")
	if !Finalize(cross(cur), id) {
		t.Fatal("zero should satisfy EQ 0")
	}
	mustAbort(t, "invalid Boolean threshold", func() {
		CreateMarket(cross(cur), "Bad boolean", Boolean, EQ, "2",
			"0", nowUnix()+3600, 0, true)
	})
}

func TestRangeCondition(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Range oracle market", Range, EQ,
		"10", "20", nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, "15", "0", "")
	if !Finalize(cross(cur), marketId) {
		t.Fatal("15 should be inside 10 to 20")
	}
}

func TestDisputeWindowBlocksEarlyFinalize(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Dispute window market", Scalar, GT,
		"1", "0", nowUnix()+3600, 60, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, "5", "0", "")
	mustAbort(t, "finalize inside dispute window", func() {
		Finalize(cross(cur), marketId)
	})
	testing.SkipHeights(20)
	outcome := Finalize(cross(cur), marketId)
	if !outcome {
		t.Fatal("expected YES after the dispute window")
	}
}

func TestUnregisteredReporterRejected(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Unregistered reporter", Scalar, GT,
		"1", "0", nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "unregistered report", func() {
		SubmitReport(cross(cur), marketId, "5", "0", "")
	})
}

func TestSignatureRequired(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	SetRequireSignature(cross(cur), true)
	marketId, _ := CreateMarket(cross(cur), "Signature market", Scalar, GT,
		"1", "0", nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "report without signature", func() {
		SubmitReport(cross(cur), marketId, "5", "0", "")
	})
}

func TestNoReportMeansNoSettlement(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Silent market", Scalar, GT,
		"1", "0", nowUnix()+3600, 0, true)
	mustAbort(t, "finalize without report", func() {
		Finalize(cross(cur), marketId)
	})
}

func TestWalletRejectsInvalidConditionsBeforeRegistration(cur realm, t *testing.T) {
	resetRealm()
	close := nowUnix() + 3600
	before := pamm.MarketCount()
	for i, args := range []struct {
		kind Kind
		op   Op
		lo   string
		hi   string
	}{
		{Kind(-1), GTE, "1", "0"},
		{Scalar, Op(42), "1", "0"},
		{Range, EQ, "2", "1"},
		{Scalar, GT, "1.2", "0"},
		{Boolean, EQ, "2", "0"},
	} {
		testing.SetRealm(testing.NewUserRealm(alice()))
		if exc := revive(func() {
			CreateMarket(cross(cur), "Invalid wallet condition", args.kind, args.op, args.lo, args.hi, close, 0, false)
		}); exc == nil {
			t.Fatalf("invalid condition %d was accepted", i)
		}
	}
	if MarketCount() != 0 || pamm.MarketCount() != before {
		t.Fatal("invalid wallet condition registered a market")
	}
}
