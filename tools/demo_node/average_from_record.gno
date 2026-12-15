// Third node transaction of the live demo. It carries no proof.
//
// The transaction opens the opposite market on the range that the previous
// transaction proved, an average below 1400 USDC, and settles it from the average
// that the state oracle recorded. The two markets must settle on opposite sides.
package main

import (
	"time"

	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver"
)

func main(cur realm) {
	firstId, _ := resolver.TwapMarketAt(resolver.TwapMarketCount() - 1)
	first, _ := resolver.TwapConditionOf(firstId)
	marketId, _ := resolver.CreateTwapMarket(cross(cur), "USDC/WETH average below 1400 USDC, same range as "+firstId,
		first.ChainId, first.Contract, first.CumulativeSlot, first.TimestampSlot, first.BlockA, first.BlockB,
		first.Decimals, resolver.LT, first.Threshold.String(), "0", time.Now().Unix()+7200, 0, true)
	outcome := resolver.ResolveTwapFromVerifiedAverage(cross(cur), marketId)
	if outcome == resolver.OutcomeOf(firstId) {
		panic("the opposite markets settled on the same side")
	}
	println("average market", marketId, "settled from the record, outcome", outcome)
}
