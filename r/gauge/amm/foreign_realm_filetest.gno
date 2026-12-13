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

	"gno.land/p/gauge/feehook"
	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/amm"
	"gno.land/r/gauge/shares"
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
		math.I64(500_000), math.I64(500_000), uint256.Zero(), uint256.Zero(), lp)
	testing.SkipHeights(1)
	out := amm.SwapExactIn(cross(cur), lp, poolId, math.I64(1_000), uint256.Zero(), true, lp)
	in := amm.SwapExactOut(cross(cur), lp, poolId, math.I64(1_000), math.I64(10_000), false, lp)
	a0, a1 := amm.RemoveLiquidity(cross(cur), lp, poolId, math.I64(1_000), uint256.Zero(), uint256.Zero(), lp)
	before := state(poolId)

	now := amm.TimestampLast(poolId)
	r0, r1 := amm.Reserves(poolId)
	s0, s1, _, _, supply := amm.PoolState(poolId, now)
	held := amm.GetPool(poolId)
	for _, v := range []*uint256.Uint{
		used0, used1, liquidity, out, in, a0, a1,
		r0, r1, s0, s1, supply, amm.LpSupply(poolId), amm.Cumulative0(poolId),
		amm.CumulativeAt(poolId, now, true), amm.CumulativeAt(poolId, now, false),
		amm.QuoteExactIn(poolId, math.I64(1_000), true, now),
		amm.QuoteExactOut(poolId, math.I64(1_000), true, now),
		held.Reserve0, held.Reserve1, held.Price0Cumulative, held.Price1Cumulative, held.KLast, held.Supply,
	} {
		v.SetUint64(7)
	}

	far := int64(2_000_000_000)
	p := amm.GetPool(poolId)
	p.AddLiquidity(math.I64(1_000), math.I64(1_000), uint256.Zero(), uint256.Zero(), far)
	p.SwapExactIn(math.I64(1_000), uint256.Zero(), true, 0, far)
	p.SwapExactOut(math.I64(10), math.I64(1_000_000), false, 0, far)
	p.RemoveLiquidity(math.I64(500), uint256.Zero(), uint256.Zero())
	p.RecordSnapshot(far, 1_000)
	p.Hook.History.Record(far, 1_001, 1)
	p.Update(math.I64(1), math.I64(999_999), far)

	println(before)
	println(state(poolId))
}

// state formats every field of the stored pool that a pool method changes.
func state(poolId string) string {
	p := amm.GetPool(poolId)
	return p.Reserve0.String() + " " + p.Reserve1.String() + " " + p.Supply.String() + " " +
		p.KLast.String() + " " + p.Price0Cumulative.String() + " " + p.Price1Cumulative.String() + " " +
		strconv.FormatInt(p.BlockTimestampLast, 10) + " " + strconv.Itoa(p.Hook.History.Index) + " " +
		strconv.FormatInt(p.Hook.History.LastBlock, 10)
}

// Output:
// 499000 499016 499000 250000000000 1701411834604692317316873037158841057280 1701411834604692317316873037158841057280 1234567895 1 124
// 499000 499016 499000 250000000000 1701411834604692317316873037158841057280 1701411834604692317316873037158841057280 1234567895 1 124
