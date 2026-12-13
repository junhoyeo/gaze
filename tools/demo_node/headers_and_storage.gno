// First node transaction of the live demo: tools/demo_state_oracle.sh appends the
// captured fixtures to this file and sends it with `gnokey maketx run`.
//
// gnodev deploys the packages with the key that signs this transaction, so the
// signer owns the registry. It registers the relayer key that signed the
// captured headers, submits the three headers, and settles a storage market on
// the Polygon pool liquidity from its proof.
package main

import (
	"strconv"
	"time"

	"gno.land/p/gauge/math"
	"gno.land/p/onbloc/uint256/v0"
	"gno.land/r/gauge/resolver"
	"gno.land/r/gauge/stateoracle"
)

func main(cur realm) {
	poly := livePolygonPool
	stateoracle.RegisterRelayer(cross(cur), cur.Address(), poly.RelayerPubKey)
	for _, s := range []Snapshot{poly, liveEthereumPairA, liveEthereumPairB} {
		stateoracle.SubmitHeader(cross(cur), s.ChainId, s.BlockNumber, s.Timestamp, s.StateRoot, s.HeaderSignature)
	}
	println("headers:", stateoracle.HeaderCount())

	slot := poly.SlotKeys[0]
	marketId, _ := resolver.CreateStorageMarket(cross(cur),
		"Polygon pool liquidity above one at block "+strconv.FormatUint(poly.BlockNumber, 10),
		poly.ChainId, poly.Account, slot, poly.BlockNumber, resolver.GTE, math.I64(1), uint256.Zero(),
		time.Now().Unix()+7200, 0, true)
	outcome := resolver.ResolveFromStateOracle(cross(cur), marketId, poly.BlockNumber,
		poly.AccountProof, poly.SlotProof(slot))
	condition, _ := resolver.StorageConditionOf(marketId)
	if outcome != condition.Value.Gte(math.I64(1)) {
		panic("the storage market disagrees with the verified liquidity")
	}
	println("storage market", marketId, "value", condition.Value.String(), "outcome", outcome)
}
