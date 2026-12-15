package orderbook

import (
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
)

func TestBookSnapshotCarriesPreFoldScaleAndEndedCycle(t *testing.T) {
	resetRealm()
	a := newLevelAccount("unregistered-snapshot-model")
	u := newPosition()
	deposit := math.I64(4_611_686_018_427_387_904)
	a.deposit(u, deposit)
	a.fill(math.Sub(deposit, math.I64(1)), math.I64(5))
	oldScale := a.Live.Scale
	a.Live.fold(a.Inventory)
	if a.Live.Scale < 2 || a.Live.sum(oldScale).IsZero() {
		t.Fatal("fixture did not rescale through an earned old index")
	}
	payload := bookCycleSnapshotJSON(a.Live, oldScale)
	if strings.Count(payload, "\"sum\":") != 2 || !strings.Contains(payload,
		snapshotObject(snapshotAmount("scale", "0"), snapshotAmount("sum", a.Live.sum(0).String()))) {
		t.Fatal("cycle delta dropped a scale modified by the fold")
	}
	cycle := a.Cycle
	a.fill(math.I64(1), math.I64(2))
	final := ended.Get(cycleKey(a.Id, cycle)).(*endedCycle).Final
	if a.Cycle != cycle+1 || !strings.Contains(bookCycleSnapshotJSON(final, final.Scale), "\"earned\":\"7\"") {
		t.Fatal("final cycle receipt was replaced by the next empty cycle")
	}
	if a.pending(u).String() != "7" {
		t.Fatal("snapshots changed the dormant maker's exact payout")
	}
}

func TestBookSnapshotPayloadFitsNativeEventLimit(t *testing.T) {
	maximum := math.ParseDecimal("115792089237316195423570985008687907853269984665640564039457584007913129639935")
	s := newCycleSums()
	s.Scale = 1
	s.Product, s.SegmentDepth, s.SegmentEarned, s.Earned = maximum, maximum, maximum, maximum
	s.Sums.Set(padded(0), maximum)
	s.Sums.Set(padded(1), maximum)
	if size := len(bookCycleSnapshotJSON(s, 0)); size > 4096 {
		t.Fatalf("cycle event attribute exceeds native bound: %d", size)
	}
	u := newPosition()
	u.Amount, u.Product, u.Sum, u.Taken, u.Accrued, u.Paid = maximum, maximum, maximum, maximum, maximum, maximum
	if size := len(bookPositionSnapshotJSON(u)); size > 4096 {
		t.Fatalf("position event attribute exceeds native bound: %d", size)
	}
}
