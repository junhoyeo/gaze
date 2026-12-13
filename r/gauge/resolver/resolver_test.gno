package resolver

import (
	"testing"
	"time"

	"gno.land/p/gauge/math"
	"gno.land/p/nt/avl/v0"
	"gno.land/p/nt/testutils/v0"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/pamm"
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
		math.I64(100), uint256.Zero(), nowUnix()+3600, 0, true)

	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, math.I64(150), uint256.Zero(), "")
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
		math.I64(100), uint256.Zero(), nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, math.I64(99), uint256.Zero(), "")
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
		threshold, uint256.Zero(), nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, math.I64(3), math.I64(2), "")
	if !Finalize(cross(cur), marketId) {
		t.Fatal("ratio of 1.5 should satisfy the 1.5 threshold")
	}
}

func TestBooleanCondition(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Boolean oracle market", Boolean, EQ,
		uint256.One(), uint256.Zero(), nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, math.I64(2), uint256.Zero(), "")
	if !Finalize(cross(cur), marketId) {
		t.Fatal("any nonzero value should satisfy EQ 1")
	}
	id, _ := CreateMarket(cross(cur), "Boolean false", Boolean, EQ,
		uint256.Zero(), uint256.Zero(), nowUnix()+3600, 0, true)
	SubmitReport(cross(cur), id, uint256.Zero(), uint256.Zero(), "")
	if !Finalize(cross(cur), id) {
		t.Fatal("zero should satisfy EQ 0")
	}
	mustAbort(t, "invalid Boolean threshold", func() {
		CreateMarket(cross(cur), "Bad boolean", Boolean, EQ, math.I64(2),
			uint256.Zero(), nowUnix()+3600, 0, true)
	})
}

func TestRangeCondition(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Range oracle market", Range, EQ,
		math.I64(10), math.I64(20), nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, math.I64(15), uint256.Zero(), "")
	if !Finalize(cross(cur), marketId) {
		t.Fatal("15 should be inside 10 to 20")
	}
}

func TestDisputeWindowBlocksEarlyFinalize(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	marketId, _ := CreateMarket(cross(cur), "Dispute window market", Scalar, GT,
		math.I64(1), uint256.Zero(), nowUnix()+3600, 60, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SubmitReport(cross(cur), marketId, math.I64(5), uint256.Zero(), "")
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
		math.I64(1), uint256.Zero(), nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(bob()))
	mustAbort(t, "unregistered report", func() {
		SubmitReport(cross(cur), marketId, math.I64(5), uint256.Zero(), "")
	})
}

func TestSignatureRequired(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	RegisterRelayer(cross(cur), alice(), "0000000000000000000000000000000000000000000000000000000000000000")
	SetRequireSignature(cross(cur), true)
	marketId, _ := CreateMarket(cross(cur), "Signature market", Scalar, GT,
		math.I64(1), uint256.Zero(), nowUnix()+3600, 0, true)
	testing.SetRealm(testing.NewUserRealm(alice()))
	mustAbort(t, "report without signature", func() {
		SubmitReport(cross(cur), marketId, math.I64(5), uint256.Zero(), "")
	})
}

func TestNoReportMeansNoSettlement(cur realm, t *testing.T) {
	resetRealm()
	testing.SetRealm(testing.NewUserRealm(alice()))
	marketId, _ := CreateMarket(cross(cur), "Silent market", Scalar, GT,
		math.I64(1), uint256.Zero(), nowUnix()+3600, 0, true)
	mustAbort(t, "finalize without report", func() {
		Finalize(cross(cur), marketId)
	})
}
