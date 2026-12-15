// Second node transaction of the live demo: tools/demo_state_oracle.sh appends the
// two Ethereum pair captures to this file and sends it with `gnokey maketx run`.
//
// The transaction opens a market on the average price of the USDC/WETH pair and
// settles it from the six proofs. The average covers the seconds between the last
// updates that the pair recorded at or before the two blocks, which can be longer
// than the time between the blocks. The price moves between runs, so the script
// derives the expected answer from the verified price and aborts when the market
// disagrees, whichever side that is.
package main

import (
	"strconv"
	"strings"
	"time"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle"
)

func main(cur realm) {
	a := liveEthereumPairA
	b := liveEthereumPairB
	cumulativeSlot := a.SlotKeys[2]
	timestampSlot := a.SlotKeys[0]
	threshold := math.ParseDecimal("1400000000000000000000")
	marketId, _ := resolver.CreateTwapMarket(cross(cur),
		"USDC/WETH average at or above 1400 USDC between the pair updates recorded at blocks "+
			strconv.FormatUint(a.BlockNumber, 10)+" and "+strconv.FormatUint(b.BlockNumber, 10),
		a.ChainId, a.Account, cumulativeSlot, timestampSlot, a.BlockNumber, b.BlockNumber, 12, resolver.GTE,
		threshold.String(), "0", time.Now().Unix()+7200, 0, true)
	outcome := resolver.ResolveTwapFromStateOracle(cross(cur), marketId,
		proofString(a.AccountProof), proofString(a.SlotProof(cumulativeSlot)), proofString(a.SlotProof(timestampSlot)),
		proofString(b.AccountProof), proofString(b.SlotProof(cumulativeSlot)), proofString(b.SlotProof(timestampSlot)))
	price, _ := stateoracle.TwapPriceOf(a.ChainId, a.BlockNumber, b.BlockNumber, a.Account,
		cumulativeSlot, timestampSlot, 12)
	if outcome != price.Gte(threshold) {
		panic("the average market disagrees with the verified price")
	}
	println("average market", marketId, "price", price.String(), "outcome", outcome)
}

// proofString joins the nodes of one captured proof into the single string that
// the realm entry points take.
func proofString(nodes []string) string {
	return strings.Join(nodes, ",")
}
