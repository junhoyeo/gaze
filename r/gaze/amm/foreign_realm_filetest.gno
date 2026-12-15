// PKGPATH: gno.land/r/test/foreign

// A realm outside the deployment changes every amount that the AMM hands out:
// the results of its entry points, the results of its views, and the pools that
// GetPool returns. A method of a package type runs with the storage of the
// realm that owns its receiver, so each change below would reach the stored
// pool if the AMM handed out a value that it keeps. The stored pool must read
// the same before and after.
package foreign

import (
	"strconv"
	"testing"

	poolmath "gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/feehook"
	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/amm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/shares"
)

func main(cur realm) {
	lp := address("g1alice0000000000000000000000000000000000")
	id0, id1, _, poolId := amm.PoolKey("foreign-yes", "foreign-no", "foreign")
	testing.SetRealm(testing.NewCodeRealm(shares.PammPath))
	shares.Mint(cross(cur), lp, id0, math.I64(1_000_000))
	shares.Mint(cross(cur), lp, id1, math.I64(1_000_000))
	amm.OpenMarket(cross(cur), id0, id1, "foreign", "foreign-market", 2_000_000_000, true,
		feehook.DefaultConfig())
	testing.SetRealm(testing.NewUserRealm(lp))
	used0, used1, liquidity := amm.AddLiquidity(cross(cur), lp, id0, id1, "foreign",
		500_000, 500_000, 0, 0, lp)
	testing.SkipHeights(1)
	out := amm.SwapExactIn(cross(cur), lp, poolId, 1_000, 0, true, lp)
	in := amm.SwapExactOut(cross(cur), lp, poolId, 1_000, 10_000, false, lp)
	a0, a1 := amm.RemoveLiquidity(cross(cur), lp, poolId, 1_000, 0, 0, lp)
	// A full vault window later, the window covers every state above.
	testing.SkipHeights(poolmath.WindowSeconds / 5)
	before := state(poolId)

	now := amm.TimestampLast(poolId)
	r0, r1 := amm.Reserves(poolId)
	s0, s1, _, _, supply := amm.PoolState(poolId, now)
	held := amm.GetPool(poolId)
	_, _, depth, _ := amm.VaultWindow(poolId)
	for _, v := range []*uint256.Uint{
		used0, used1, liquidity, out, in, a0, a1, depth,
		r0, r1, s0, s1, supply, amm.LpSupply(poolId),
		amm.CumulativeAt(poolId), amm.CumulativeAtClose(poolId),
		amm.QuoteExactIn(poolId, math.I64(1_000), true, now),
		amm.QuoteExactOut(poolId, math.I64(1_000), true, now),
		held.Reserve0, held.Reserve1, held.YesCumulative, held.YesCumulativeAtClose, held.KLast, held.Supply,
	} {
		v.SetUint64(7)
	}

	far := int64(2_000_000_000)
	p := amm.GetPool(poolId)
	p.AddLiquidity(math.I64(1_000), math.I64(1_000), uint256.Zero(), uint256.Zero(), far, 1_000)
	p.SwapExactIn(math.I64(1_000), uint256.Zero(), true, 0, far, 1_000)
	p.SwapExactOut(math.I64(10), math.I64(1_000_000), false, 0, far, 1_000)
	p.RemoveLiquidity(math.I64(500), uint256.Zero(), uint256.Zero(), far, 1_000)
	p.RecordSnapshot(far, 1_000)
	p.Hook.History.Record(far, 1_001, 1)
	p.Update(math.I64(1), math.I64(999_999), far, 1_001)
	p.RestartWindow(far)

	println(before)
	println(state(poolId))
}

// state formats every field of the stored pool that a pool method changes, and
// its vault window.
func state(poolId string) string {
	p := amm.GetPool(poolId)
	high, low, depth, ready := amm.VaultWindow(poolId)
	return p.Reserve0.String() + " " + p.Reserve1.String() + " " + p.Supply.String() + " " +
		p.KLast.String() + " " + p.YesCumulative.String() + " " + p.YesCumulativeAtClose.String() + " " +
		strconv.FormatInt(p.BlockTimestampLast, 10) + " " + strconv.FormatInt(p.OpenHeight, 10) + " " +
		strconv.FormatInt(p.OpenYesBps, 10) + " " + strconv.Itoa(p.Hook.History.Index) + " " +
		strconv.FormatInt(p.Hook.History.LastBlock, 10) + " " + strconv.FormatInt(high, 10) + " " +
		strconv.FormatInt(low, 10) + " " + depth.String() + " " + strconv.FormatBool(ready)
}

// Output:
// 499000 499016 499000 250000000000 2500000000000000000 0 1234567895 124 5000 1 124 5001 4990 499000 true
// 499000 499016 499000 250000000000 2500000000000000000 0 1234567895 124 5000 1 124 5001 4990 499000 true
