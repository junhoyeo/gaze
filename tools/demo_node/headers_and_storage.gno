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
	"strings"
	"time"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/math"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/resolver"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/stateoracle"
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
		poly.ChainId, poly.Account, slot, poly.BlockNumber, resolver.GTE, "1", "0",
		time.Now().Unix()+7200, 0, true)
	outcome := resolver.ResolveFromStateOracle(cross(cur), marketId,
		proofString(poly.AccountProof), proofString(poly.SlotProof(slot)))
	condition, _ := resolver.StorageConditionOf(marketId)
	if outcome != condition.Value.Gte(math.I64(1)) {
		panic("the storage market disagrees with the verified liquidity")
	}
	println("storage market", marketId, "value", condition.Value.String(), "outcome", outcome)
}

// proofString joins the nodes of one captured proof into the single string that
// the realm entry points take.
func proofString(nodes []string) string {
	return strings.Join(nodes, ",")
}
