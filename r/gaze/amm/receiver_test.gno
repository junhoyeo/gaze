package amm

import (
	"crypto/bech32"
	"strings"
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/nt/testutils/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

// TestUserCallsCheckTheReceiver covers the destination of the four entry points
// that pay out of a pool. A MsgCall passes it as a string that nothing checks,
// and the share ledger keeps a balance under any string, so shares sent to a
// destination that no account acts from could never move again. A user call
// aborts for an empty destination, a typo, and the upper case and bech32m
// spellings of Carol's address, which address.IsValid accepts, before a share
// moves or a pool opens. Carol's canonical address then receives the output of
// each entry point.
func TestUserCallsCheckTheReceiver(cur realm, t *testing.T) {
	resetRealm()
	id0, id1, _, poolId := PoolKey("receiver-yes", "receiver-no", "30")
	seedShares(cur, alice(), id0, id1, 1_000_000)
	testing.SetRealm(testing.NewUserRealm(alice()))
	_, _, minted := AddLiquidity(cross(cur), alice(), id0, id1, "30", 500_000, 500_000, 0, 0, alice())

	carol := testutils.TestAddress("carol")
	_, data, err := bech32.Decode(carol.String())
	if err != nil {
		t.Fatalf("decode carol: %v", err)
	}
	bech32m, _ := bech32.EncodeM("g", data)
	r0, r1 := Reserves(poolId)
	for _, bad := range []address{"", "g1typo", address(strings.ToUpper(carol.String())), address(bech32m)} {
		label := " to " + bad.String()
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "AddLiquidity"+label, "VALIDATION invalid receiver address", func() {
			AddLiquidity(cross(cur), alice(), "receiver-new-yes", "receiver-new-no", "30", 1_000, 1_000, 0, 0, bad)
		})
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "RemoveLiquidity"+label, "VALIDATION invalid receiver address", func() {
			RemoveLiquidity(cross(cur), alice(), poolId, 1_000, 0, 0, bad)
		})
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "SwapExactIn"+label, "VALIDATION invalid receiver address", func() {
			SwapExactIn(cross(cur), alice(), poolId, 1_000, 0, true, bad)
		})
		testing.SetRealm(testing.NewUserRealm(alice()))
		mustAbortWith(t, "SwapExactOut"+label, "VALIDATION invalid receiver address", func() {
			SwapExactOut(cross(cur), alice(), poolId, 1_000, 2_000, true, bad)
		})
	}
	a0, a1 := Reserves(poolId)
	if PoolCount() != 1 || !a0.Eq(r0) || !a1.Eq(r1) || !shares.BalanceOf(alice(), id0).Eq(math.I64(500_000)) ||
		!shares.BalanceOf(alice(), id1).Eq(math.I64(500_000)) || !shares.BalanceOf(alice(), LpId(poolId)).Eq(minted) {
		t.Fatal("a refused destination moved shares or opened a pool")
	}

	testing.SetRealm(testing.NewUserRealm(alice()))
	_, _, lp := AddLiquidity(cross(cur), alice(), id0, id1, "30", 10_000, 10_000, 0, 0, carol)
	testing.SetRealm(testing.NewUserRealm(alice()))
	out0, out1 := RemoveLiquidity(cross(cur), alice(), poolId, 1_000, 0, 0, carol)
	testing.SetRealm(testing.NewUserRealm(alice()))
	swapped := SwapExactIn(cross(cur), alice(), poolId, 1_000, 0, true, carol)
	testing.SetRealm(testing.NewUserRealm(alice()))
	SwapExactOut(cross(cur), alice(), poolId, 1_000, 2_000, true, carol)
	if !shares.BalanceOf(carol, LpId(poolId)).Eq(lp) || !shares.BalanceOf(carol, id0).Eq(out0) ||
		!shares.BalanceOf(carol, id1).Eq(math.Add(math.Add(out1, swapped), math.I64(1_000))) {
		t.Fatal("carol did not receive the output sent to her")
	}
}
