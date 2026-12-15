package router

import (
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
)

// A reader must receive the scale a sale just left, even though the current
// scale is now several entries later. Otherwise a passive depositor loses
// its historical sale receipt in event replay.
func TestVaultSnapshotKeepsChangedScaleAndReset(t *testing.T) {
	v, owner := newVaultSide(), newSideStake()
	deposit := math.I64(4_611_686_018_427_387_904)
	v.deposit(owner, deposit)
	v.advance(19)
	oldScale := v.scale
	v.sale(math.Sub(deposit, math.I64(1)), math.I64(5))
	if v.scale < 2 || v.sumAt(oldScale).IsZero() {
		t.Fatal("fixture did not rescale past the sale's index")
	}
	empty := sideAward{pot: zero(), exposure: zero()}
	payload := vaultSideSnapshotJSON(v, oldScale, empty)
	old := vaultIndexJSON(v, oldScale)
	if !strings.Contains(payload, old) || !strings.Contains(payload, vaultIndexJSON(v, v.scale)) ||
		strings.Count(payload, "\"sum\":") != 2 || !strings.Contains(payload, "\"resetIndices\":false") {
		t.Fatal("snapshot omitted the mutated old scale or exceeded its two-index bound")
	}
	if !v.gain(owner).Eq(math.I64(4)) {
		t.Fatal("snapshot changed the depositor's rounded sale receipt")
	}
	v.withdraw(owner, deposit)
	reset := vaultSideSnapshotJSON(v, oldScale, empty)
	if !strings.Contains(reset, "\"resetIndices\":true") || strings.Count(reset, "\"sum\":") != 1 {
		t.Fatal("empty-side reset must discard previous indices in replay")
	}
}

func TestVaultSnapshotPayloadFitsNativeEventLimit(t *testing.T) {
	maximum := math.ParseDecimal("115792089237316195423570985008687907853269984665640564039457584007913129639935")
	v := newVaultSide()
	v.total, v.product, v.collateral, v.unowned = maximum, maximum, maximum, maximum
	v.ownedTime, v.pot, v.credited, v.released = maximum, maximum, maximum, maximum
	v.scale, v.deposits = 1, 1
	v.sums, v.times = append(v.sums, maximum), append(v.times, maximum)
	v.sums[0], v.times[0] = maximum, maximum
	award := sideAward{pot: maximum, exposure: maximum, dt: 9_223_372_036_854_775_807}
	if size := len(vaultSideSnapshotJSON(v, 0, award)); size > 4096 {
		t.Fatalf("side event attribute exceeds the native 4096-byte bound: %d", size)
	}
	st := newSideStake()
	st.amount, st.product, st.sum, st.time = maximum, maximum, maximum, maximum
	st.pending, st.pendingRewards, st.claimed, st.score = maximum, maximum, maximum, maximum
	if size := len(vaultStakeSnapshotJSON(st)); size > 4096 {
		t.Fatalf("stake event attribute exceeds the native bound: %d", size)
	}
}
